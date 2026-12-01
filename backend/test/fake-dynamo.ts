// In-memory DynamoDB for handler tests. It evaluates the condition and update
// expressions the Lambdas actually use (attribute_(not_)exists, =, <, >, AND,
// OR, parentheses, SET a = b + :c), so tests exercise the real conditional
// writes: one active incident, single-use team codes, idempotent log entries.

type Value = { S?: string; N?: string; BOOL?: boolean; NULL?: boolean };
type Item = Record<string, Value>;

export class ConditionFailed extends Error {
  name = 'ConditionalCheckFailedException';
}

export class FakeDynamo {
  tables = new Map<string, Map<string, Item>>();

  constructor(private keys: Record<string, string[]>) {}

  private keyOf(table: string, item: Item) {
    const attrs = this.keys[table];
    if (!attrs) throw new Error(`fake dynamo: unknown table ${table}`);
    return attrs.map((a) => JSON.stringify(item[a])).join('|');
  }

  private table(name: string) {
    if (!this.tables.has(name)) this.tables.set(name, new Map());
    return this.tables.get(name)!;
  }

  get(table: string, key: Item) {
    return this.table(table).get(this.keyOf(table, key));
  }

  all(table: string) {
    return [...this.table(table).values()];
  }

  /** Handles one SDK command by class name. */
  async send(command: string, input: any): Promise<any> {
    switch (command) {
      case 'GetItemCommand':
        return { Item: this.get(input.TableName, input.Key) };
      case 'PutItemCommand':
        this.check(input.TableName, input.Item, input);
        this.table(input.TableName).set(this.keyOf(input.TableName, input.Item), structuredClone(input.Item));
        return {};
      case 'DeleteItemCommand':
        this.check(input.TableName, input.Key, input);
        this.table(input.TableName).delete(this.keyOf(input.TableName, input.Key));
        return {};
      case 'UpdateItemCommand':
        return { Attributes: this.update(input) };
      case 'QueryCommand': {
        const [, attr, placeholder] = /^(\w+) = (:\w+)$/.exec(input.KeyConditionExpression)!;
        const want = JSON.stringify(input.ExpressionAttributeValues[placeholder]);
        const sortKey = this.keys[input.TableName][1];
        const items = this.all(input.TableName)
          .filter((i) => JSON.stringify(i[attr]) === want)
          .sort((a, b) => (sortKey ? String(a[sortKey].S).localeCompare(String(b[sortKey].S)) : 0));
        if (input.ScanIndexForward === false) items.reverse();
        return { Items: structuredClone(input.Limit ? items.slice(0, input.Limit) : items) };
      }
      case 'ScanCommand':
        return { Items: structuredClone(this.all(input.TableName)) };
      case 'TransactWriteItemsCommand': {
        // All conditions first, then all writes: all or nothing.
        try {
          for (const t of input.TransactItems) {
            const op = t.Put ?? t.Delete ?? t.Update;
            this.check(op.TableName, t.Put ? op.Item : op.Key, op);
          }
        } catch (error) {
          if (error instanceof ConditionFailed) throw Object.assign(new Error('cancelled'), { name: 'TransactionCanceledException' });
          throw error;
        }
        for (const t of input.TransactItems) {
          if (t.Put) await this.send('PutItemCommand', { ...t.Put, ConditionExpression: undefined });
          if (t.Delete) await this.send('DeleteItemCommand', { ...t.Delete, ConditionExpression: undefined });
          if (t.Update) this.update({ ...t.Update, ConditionExpression: undefined });
        }
        return {};
      }
      default:
        throw new Error(`fake dynamo: ${command} not supported`);
    }
  }

  private update(input: any) {
    const table = this.table(input.TableName);
    const key = this.keyOf(input.TableName, input.Key);
    this.check(input.TableName, input.Key, input);
    const item: Item = structuredClone(table.get(key) ?? input.Key);
    const names = input.ExpressionAttributeNames ?? {};
    const values = input.ExpressionAttributeValues ?? {};
    const name = (n: string) => names[n] ?? n;
    for (const assignment of input.UpdateExpression.replace(/^SET /, '').split(/,\s*/)) {
      const [target, expr] = assignment.split(/\s*=\s*/);
      const sum = /^(\S+) \+ (:\w+)$/.exec(expr);
      item[name(target)] = sum
        ? { N: String(Number(item[name(sum[1])]?.N ?? 0) + Number(values[sum[2]].N)) }
        : values[expr];
    }
    table.set(key, item);
    return structuredClone(item);
  }

  private check(table: string, key: Item, input: any) {
    if (!input.ConditionExpression) return;
    const current = this.table(table).get(this.keyOf(table, key));
    const ok = evaluate(input.ConditionExpression, current, input.ExpressionAttributeNames ?? {}, input.ExpressionAttributeValues ?? {});
    if (!ok) throw new ConditionFailed('condition failed');
  }
}

/** Evaluates a DynamoDB condition expression against an item (or no item). */
function evaluate(expression: string, item: Item | undefined, names: Record<string, string>, values: Record<string, Value>): boolean {
  const tokens = expression.match(/\(|\)|AND|OR|attribute_not_exists\(\S+?\)|attribute_exists\(\S+?\)|[#:\w]+\s*(?:=|<|>)\s*[#:\w]+/g) ?? [];
  let i = 0;
  const attr = (name: string) => item?.[names[name] ?? name];
  const operand = (token: string): Value | undefined => (token.startsWith(':') ? values[token] : attr(token));
  const compare = (a: Value | undefined, b: Value | undefined, op: string) => {
    if (!a || !b) return false;
    const av = a.N !== undefined ? Number(a.N) : a.S ?? a.BOOL;
    const bv = b.N !== undefined ? Number(b.N) : b.S ?? b.BOOL;
    return op === '=' ? av === bv : op === '<' ? (av as any) < (bv as any) : (av as any) > (bv as any);
  };
  const primary = (): boolean => {
    const token = tokens[i++];
    if (token === '(') {
      const value = or();
      i++; // ')'
      return value;
    }
    let m = /^attribute_not_exists\((\S+)\)$/.exec(token);
    if (m) return attr(m[1]) === undefined;
    m = /^attribute_exists\((\S+)\)$/.exec(token);
    if (m) return attr(m[1]) !== undefined;
    m = /^([#:\w]+)\s*(=|<|>)\s*([#:\w]+)$/.exec(token)!;
    return compare(operand(m[1]), operand(m[3]), m[2]);
  };
  const and = (): boolean => {
    let value = primary();
    while (tokens[i] === 'AND') {
      i++;
      value = primary() && value;
    }
    return value;
  };
  const or = (): boolean => {
    let value = and();
    while (tokens[i] === 'OR') {
      i++;
      value = and() || value;
    }
    return value;
  };
  return or();
}

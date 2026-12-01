// @ts-check
// Checking and using team codes stored in the TeamCodes table. Used at
// sign-up (signup/handler.mjs) and when an existing account joins the team
// (POST /me/join in incidents/handler.mjs).

import { DynamoDBClient, GetItemCommand, UpdateItemCommand } from '@aws-sdk/client-dynamodb';
import { codeStatus, hashCode, STATUS_MESSAGES } from './codes.mjs';

const dynamo = new DynamoDBClient({});

export class CodeRefused extends Error {}

/** @param {Record<string, any> | undefined} item */
export function codeFromItem(item) {
  if (!item) return null;
  return {
    hash: String(item.codeHash.S),
    role: String(item.role.S),
    expiresAtMs: Number(item.expiresAtMs.N),
    uses: Number(item.uses?.N ?? 0),
    maxUses: item.maxUses?.N ? Number(item.maxUses.N) : null,
    revoked: item.revoked?.BOOL === true,
    createdByEmail: item.createdByEmail?.S ?? null,
    createdAt: item.createdAt?.S ?? null,
  };
}

/**
 * The code's record and whether it can be used now, or null if no such code.
 * @param {string} table @param {string} code @param {number} nowMs
 */
export async function checkCode(table, code, nowMs) {
  const { Item } = await dynamo.send(new GetItemCommand({ TableName: table, Key: { codeHash: { S: hashCode(code) } } }));
  const record = codeFromItem(Item);
  return record ? { ...record, status: codeStatus(record, nowMs) } : null;
}

/**
 * Uses the code once and returns the role it grants. The use count, expiry
 * and revocation are checked in the same write, so two people can't both take
 * the last use. Throws CodeRefused with a message for the person.
 * @param {string} table @param {string} code @param {number} nowMs
 * @returns {Promise<string>}
 */
export async function useCode(table, code, nowMs) {
  try {
    const { Attributes } = await dynamo.send(
      new UpdateItemCommand({
        TableName: table,
        Key: { codeHash: { S: hashCode(code) } },
        UpdateExpression: 'SET uses = uses + :one, lastUsedAt = :now',
        ConditionExpression:
          'attribute_exists(codeHash) AND revoked = :no AND expiresAtMs > :nowMs AND (attribute_not_exists(maxUses) OR uses < maxUses)',
        ExpressionAttributeValues: {
          ':one': { N: '1' },
          ':no': { BOOL: false },
          ':nowMs': { N: String(nowMs) },
          ':now': { S: new Date(nowMs).toISOString().replace(/\.\d{3}Z$/, 'Z') },
        },
        ReturnValues: 'ALL_NEW',
      }),
    );
    return String(Attributes?.role?.S);
  } catch (error) {
    if (/** @type {any} */ (error)?.name !== 'ConditionalCheckFailedException') throw error;
    const record = await checkCode(table, code, nowMs);
    const status = record?.status ?? 'unknown';
    throw new CodeRefused(STATUS_MESSAGES[/** @type {keyof typeof STATUS_MESSAGES} */ (status === 'active' ? 'used_up' : status)]);
  }
}

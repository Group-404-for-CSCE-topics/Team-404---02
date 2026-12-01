import { App } from 'aws-cdk-lib';
import { MercyDronesStack } from '../lib/mercydrones-stack.ts';

const app = new App();
const context = (key: string) => app.node.tryGetContext(key);

new MercyDronesStack(app, 'MercyDrones', {
  env: {
    account: process.env.CDK_DEFAULT_ACCOUNT,
    // us-west-2 is closest to the default incident site (LA). Override with -c region=...
    region: context('region') ?? 'us-west-2',
  },
  budgetEmail: context('budgetEmail'),
  monthlyBudgetUsd: Number(context('monthlyBudgetUsd') ?? 25),
  incidentId: context('incidentId') ?? 'default',
  description: 'MercyDrones backend: sign-in, IoT permissions, tables (docs/backend-plan.md)',
});

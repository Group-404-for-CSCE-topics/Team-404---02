// Phase 1 of docs/backend-plan.md: sign-in, IoT permissions, data tables and
// a cost alarm. Drones themselves (IoT things + certificates) are registered
// with scripts/register-drone.ts, so their private keys never pass through
// CloudFormation.

import { Annotations, Aws, CfnOutput, RemovalPolicy, Stack, StackProps } from 'aws-cdk-lib';
import * as budgets from 'aws-cdk-lib/aws-budgets';
import * as cognito from 'aws-cdk-lib/aws-cognito';
import * as dynamodb from 'aws-cdk-lib/aws-dynamodb';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as iot from 'aws-cdk-lib/aws-iot';
import { Construct } from 'constructs';
import { appIotPolicy, appStatements, ArnParts, dronePolicy } from './iot-policies.ts';

export interface MercyDronesStackProps extends StackProps {
  /** Budget alert emails go here. Without it, no budget is created. */
  budgetEmail?: string;
  /** Monthly budget in USD. Alerts fire at 40 % (actual), 100 % (actual) and 100 % (forecast). */
  monthlyBudgetUsd: number;
}

export class MercyDronesStack extends Stack {
  constructor(scope: Construct, id: string, props: MercyDronesStackProps) {
    super(scope, id, props);

    // Prototype stack: everything is deleted with `cdk destroy` so nothing
    // keeps billing after the project. Change to RETAIN before real use.
    const removalPolicy = RemovalPolicy.DESTROY;
    const arnParts: ArnParts = { partition: Aws.PARTITION, region: Aws.REGION, account: Aws.ACCOUNT_ID };

    // ---------------------------------------------------------------- IoT

    const dronePolicyName = `${this.stackName}-drone`;
    new iot.CfnPolicy(this, 'DronePolicy', {
      policyName: dronePolicyName,
      policyDocument: dronePolicy(arnParts),
    });

    // Attached to each signed-in responder's Cognito identity (Phase 2,
    // POST /me/iot-attach). Needed because IoT Core checks an IoT policy on
    // authenticated Cognito identities in addition to their IAM role.
    const appPolicyName = `${this.stackName}-app`;
    new iot.CfnPolicy(this, 'AppPolicy', {
      policyName: appPolicyName,
      policyDocument: appIotPolicy(arnParts),
    });

    // ------------------------------------------------------------ Cognito

    const userPool = new cognito.UserPool(this, 'Responders', {
      // Responders are invited by an admin; strangers can't sign up.
      selfSignUpEnabled: false,
      signInAliases: { email: true },
      autoVerify: { email: true },
      accountRecovery: cognito.AccountRecovery.EMAIL_ONLY,
      passwordPolicy: { minLength: 12, requireSymbols: false },
      featurePlan: cognito.FeaturePlan.LITE,
      deletionProtection: false,
      removalPolicy,
    });

    const appClient = userPool.addClient('iOSApp', {
      authFlows: { userSrp: true },
      generateSecret: false, // Mobile apps can't keep a secret.
      preventUserExistenceErrors: true,
    });

    const identityPool = new cognito.CfnIdentityPool(this, 'IdentityPool', {
      allowUnauthenticatedIdentities: false,
      cognitoIdentityProviders: [
        {
          clientId: appClient.userPoolClientId,
          providerName: userPool.userPoolProviderName,
          serverSideTokenCheck: true, // Signed-out tokens stop working.
        },
      ],
    });

    const assumedBySignedIn = () =>
      new iam.FederatedPrincipal(
        'cognito-identity.amazonaws.com',
        {
          StringEquals: { 'cognito-identity.amazonaws.com:aud': identityPool.ref },
          'ForAnyValue:StringLike': { 'cognito-identity.amazonaws.com:amr': 'authenticated' },
        },
        'sts:AssumeRoleWithWebIdentity',
      );

    const roleFor = (id: string, description: string, canCommand: boolean) =>
      new iam.Role(this, id, {
        description,
        assumedBy: assumedBySignedIn(),
        inlinePolicies: {
          iot: iam.PolicyDocument.fromJson({
            Version: '2012-10-17',
            Statement: appStatements(arnParts, canCommand),
          }),
        },
      });

    const responderRole = roleFor('ResponderRole', 'MercyDrones responder: watch drones, no commands', false);
    const pilotRole = roleFor('PilotRole', 'MercyDrones pilot: watch drones and send commands', true);

    // Lower precedence wins, so someone in both groups gets the pilot role.
    new cognito.CfnUserPoolGroup(this, 'PilotGroup', {
      userPoolId: userPool.userPoolId,
      groupName: 'pilot',
      precedence: 0,
      roleArn: pilotRole.roleArn,
      description: 'Can send commands to drones',
    });
    new cognito.CfnUserPoolGroup(this, 'ResponderGroup', {
      userPoolId: userPool.userPoolId,
      groupName: 'responder',
      precedence: 10,
      roleArn: responderRole.roleArn,
      description: 'Can watch drones',
    });

    // The role comes from the ID token's cognito:preferred_role (the group's
    // role). Users in no group fall back to the responder role.
    new cognito.CfnIdentityPoolRoleAttachment(this, 'IdentityPoolRoles', {
      identityPoolId: identityPool.ref,
      roles: { authenticated: responderRole.roleArn },
      roleMappings: {
        userPool: {
          type: 'Token',
          ambiguousRoleResolution: 'AuthenticatedRole',
          identityProvider: `${userPool.userPoolProviderName}:${appClient.userPoolClientId}`,
        },
      },
    });

    // ----------------------------------------------------------- DynamoDB

    const table = (id: string, partitionKey: string, sortKey?: string) =>
      new dynamodb.TableV2(this, id, {
        partitionKey: { name: partitionKey, type: dynamodb.AttributeType.STRING },
        sortKey: sortKey ? { name: sortKey, type: dynamodb.AttributeType.STRING } : undefined,
        billing: dynamodb.Billing.onDemand(),
        pointInTimeRecoverySpecification: { pointInTimeRecoveryEnabled: true },
        removalPolicy,
      });

    // recordId: pin#<uuid> | boundary#<uuid> | del#<uuid>
    const annotations = table('Annotations', 'incidentId', 'recordId');
    // sk: <createdAt ISO, whole seconds>#<uuid>, so a query sorts by time
    const incidentLog = table('IncidentLog', 'incidentId', 'sk');
    const detections = table('Detections', 'incidentId', 'sk');
    // APNs endpoint per signed-in device, for push alerts (Phase 4)
    const devices = table('Devices', 'identityId');

    // ------------------------------------------------------------- Budget

    if (props.budgetEmail) {
      const alert = (type: 'ACTUAL' | 'FORECASTED', percent: number) => ({
        notification: {
          notificationType: type,
          comparisonOperator: 'GREATER_THAN',
          threshold: percent,
          thresholdType: 'PERCENTAGE',
        },
        subscribers: [{ subscriptionType: 'EMAIL', address: props.budgetEmail! }],
      });
      new budgets.CfnBudget(this, 'MonthlyBudget', {
        budget: {
          budgetName: `${this.stackName}-monthly`,
          budgetType: 'COST',
          timeUnit: 'MONTHLY',
          budgetLimit: { amount: props.monthlyBudgetUsd, unit: 'USD' },
        },
        notificationsWithSubscribers: [alert('ACTUAL', 40), alert('ACTUAL', 100), alert('FORECASTED', 100)],
      });
    } else {
      Annotations.of(this).addWarningV2(
        'mercy:no-budget',
        'No budget alert: deploy with -c budgetEmail=you@example.com to get cost emails.',
      );
    }

    // ------------------------------------------------------------ Outputs

    const out = (id: string, value: string) => new CfnOutput(this, id, { value });
    out('Region', Aws.REGION);
    out('UserPoolId', userPool.userPoolId);
    out('UserPoolClientId', appClient.userPoolClientId);
    out('IdentityPoolId', identityPool.ref);
    out('DronePolicyName', dronePolicyName);
    out('AppPolicyName', appPolicyName);
    out('AnnotationsTable', annotations.tableName);
    out('IncidentLogTable', incidentLog.tableName);
    out('DetectionsTable', detections.tableName);
    out('DevicesTable', devices.tableName);
  }
}

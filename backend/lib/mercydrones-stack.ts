// Phase 1 of docs/backend-plan.md: sign-in, IoT permissions, data tables and
// a cost alarm. Drones themselves (IoT things + certificates) are registered
// with scripts/register-drone.ts, so their private keys never pass through
// CloudFormation.

import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { Annotations, Aws, CfnOutput, Duration, RemovalPolicy, Stack, StackProps } from 'aws-cdk-lib';
import * as budgets from 'aws-cdk-lib/aws-budgets';
import * as cognito from 'aws-cdk-lib/aws-cognito';
import * as dynamodb from 'aws-cdk-lib/aws-dynamodb';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as iot from 'aws-cdk-lib/aws-iot';
import * as lambda from 'aws-cdk-lib/aws-lambda';
import { Construct } from 'constructs';
import { DroneControl, LOG_GROUP_NAME } from './drone-control.ts';
import { INCIDENTS_LOG_GROUP, IncidentsApi } from './incidents-api.ts';
import { appIotPolicy, appStatements, ArnParts, dronePolicy } from './iot-policies.ts';

/** SSM SecureString holding the team code that makes a new account a pilot. */
export const TEAM_CODE_PARAMETER = '/mercydrones/team-code';

export interface MercyDronesStackProps extends StackProps {
  /** Budget alert emails go here. Without it, no budget is created. */
  budgetEmail?: string;
  /** Monthly budget in USD. Alerts fire at 40 % (actual), 100 % (actual) and 100 % (forecast). */
  monthlyBudgetUsd: number;
  /** Incident the drone controller sends commands under (topic level 2). */
  incidentId?: string;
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

    // Team codes commanders create in the app. Keyed by the code's SHA-256,
    // so the table never holds a usable code. Purged 30 days after expiry.
    const teamCodes = new dynamodb.TableV2(this, 'TeamCodes', {
      partitionKey: { name: 'codeHash', type: dynamodb.AttributeType.STRING },
      billing: dynamodb.Billing.onDemand(),
      timeToLiveAttribute: 'purgeAtEpoch',
      pointInTimeRecoverySpecification: { pointInTimeRecoveryEnabled: true },
      removalPolicy,
    });

    // Anyone with the app can create an account (email code to confirm), but
    // it has no team role, so it sees no incident data. A team code (created by
    // a commander in the app, lambda/signup) makes it a pilot or responder.
    const signUpTriggers = new lambda.Function(this, 'SignUpTriggers', {
      description: 'MercyDrones sign-up: checks the team code and adds code holders to its role',
      runtime: lambda.Runtime.NODEJS_22_X,
      architecture: lambda.Architecture.ARM_64,
      memorySize: 128,
      timeout: Duration.seconds(5),
      code: lambda.Code.fromAsset(fileURLToPath(new URL('../lambda', import.meta.url))),
      handler: 'signup/handler.handler',
      environment: { TEAM_CODE_PARAMETER, PILOT_GROUP: 'pilot', TEAM_CODES_TABLE: teamCodes.tableName },
    });
    teamCodes.grant(signUpTriggers, 'dynamodb:GetItem', 'dynamodb:UpdateItem');
    signUpTriggers.addToRolePolicy(
      new iam.PolicyStatement({
        actions: ['ssm:GetParameter'],
        resources: [`arn:${Aws.PARTITION}:ssm:${Aws.REGION}:${Aws.ACCOUNT_ID}:parameter${TEAM_CODE_PARAMETER}`],
      }),
    );
    // userpool/* rather than this pool's ARN: the pool refers to the function
    // (as a trigger), so the function's policy can't refer back to the pool.
    signUpTriggers.addToRolePolicy(
      new iam.PolicyStatement({
        actions: ['cognito-idp:AdminAddUserToGroup'],
        resources: [`arn:${Aws.PARTITION}:cognito-idp:${Aws.REGION}:${Aws.ACCOUNT_ID}:userpool/*`],
      }),
    );

    const userPool = new cognito.UserPool(this, 'Responders', {
      selfSignUpEnabled: true,
      userVerification: { emailStyle: cognito.VerificationEmailStyle.CODE },
      lambdaTriggers: { preSignUp: signUpTriggers, postConfirmation: signUpTriggers },
      signInAliases: { email: true },
      autoVerify: { email: true },
      accountRecovery: cognito.AccountRecovery.EMAIL_ONLY,
      passwordPolicy: { minLength: 12, requireSymbols: false },
      featurePlan: cognito.FeaturePlan.LITE,
      deletionProtection: false,
      removalPolicy,
    });

    const appClient = userPool.addClient('iOSApp', {
      // userPassword: the app signs in with Cognito's plain HTTPS API (no SDK);
      // the password still only travels over TLS to Cognito.
      authFlows: { userSrp: true, userPassword: true },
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

    // Both roles can only watch over IoT; pilots fly through the drone-control
    // API, which reads the pilot group from the sign-in token.
    const roleFor = (id: string, description: string) =>
      new iam.Role(this, id, {
        description,
        assumedBy: assumedBySignedIn(),
        inlinePolicies: {
          iot: iam.PolicyDocument.fromJson({
            Version: '2012-10-17',
            Statement: appStatements(arnParts),
          }),
        },
      });

    const responderRole = roleFor('ResponderRole', 'MercyDrones responder: watch drones');
    const pilotRole = roleFor('PilotRole', 'MercyDrones pilot: watch drones (commands go through the drone-control API)');

    // Lower precedence wins, so someone in both groups gets the pilot role.
    // (Precedence only picks the IAM role, which is watch-only for everyone;
    // what each role may do is in lambda/shared/roles.mjs.)
    new cognito.CfnUserPoolGroup(this, 'IncidentCommanderGroup', {
      userPoolId: userPool.userPoolId,
      groupName: 'incident_commander',
      precedence: 1,
      roleArn: pilotRole.roleArn,
      description: 'Declares and closes incidents, appoints Field Commanders. Assigned with the AWS CLI only.',
    });
    new cognito.CfnUserPoolGroup(this, 'FieldCommanderGroup', {
      userPoolId: userPool.userPoolId,
      groupName: 'field_commander',
      precedence: 2,
      roleArn: pilotRole.roleArn,
      description: 'Launches missions, manages team codes and pilots, can take over a drone',
    });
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
    // One item per incident, plus incidentId=ACTIVE naming the active one
    const incidents = table('Incidents', 'incidentId');
    // missionId: M-<launch time ISO>-<random>, so a query sorts by time
    const missions = table('Missions', 'incidentId', 'missionId');
    // sk: <createdAt ISO, whole seconds>#<uuid>, so a query sorts by time
    const incidentLog = table('IncidentLog', 'incidentId', 'sk');
    const detections = table('Detections', 'incidentId', 'sk');
    // APNs endpoint per signed-in device, for push alerts (Phase 4)
    const devices = table('Devices', 'identityId');

    // ---------------------------------------------------- Drone controller

    // HTTP API + Lambda that publishes pilot commands and logs every one of
    // them (lib/drone-control.ts).
    const control = new DroneControl(this, 'DroneControl', {
      userPool,
      appClient,
      incidentId: props.incidentId ?? 'default',
      removalPolicy,
      incidents,
      incidentLog,
    });

    // Incident clock, missions, shared map and log, team roles and codes:
    // more routes on the same API, in their own Lambda (lib/incidents-api.ts).
    new IncidentsApi(this, 'IncidentsApi', {
      api: control.api,
      userPool,
      incidents,
      missions,
      annotations,
      incidentLog,
      teamCodes,
      removalPolicy,
    });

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
          // Changing the email replaces the budget, and AWS can't create the new
          // one while the old one still has the same name, so the name follows the email.
          budgetName: `${this.stackName}-monthly-${createHash('sha256').update(props.budgetEmail.toLowerCase()).digest('hex').slice(0, 8)}`,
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
    out('IncidentsTable', incidents.tableName);
    out('MissionsTable', missions.tableName);
    out('TeamCodesTable', teamCodes.tableName);
    out('DroneLocksTable', control.droneLocks.tableName);
    out('IncidentsLogGroup', INCIDENTS_LOG_GROUP);
    out('TeamCodeParameter', TEAM_CODE_PARAMETER);
    out('DroneApiUrl', control.apiUrl);
    out('DroneApiId', control.api.apiId);
    out('CommandLogTable', control.commandLog.tableName);
    out('CommandLogGroup', LOG_GROUP_NAME);
    out(
      'DroneControlDashboard',
      `https://${Aws.REGION}.console.aws.amazon.com/cloudwatch/home?region=${Aws.REGION}#dashboards/dashboard/${this.stackName}-DroneControl`,
    );
  }
}

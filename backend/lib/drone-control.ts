// Drone controller backend: an HTTP API the app calls to fly a drone, and
// the AWS trail that shows each request (see lambda/drone-control/handler.mjs).
//
//   App ──HTTPS + Cognito ID token──▶ API Gateway ──▶ Lambda ──MQTT──▶ drone
//                                                       │
//                       CommandLog table ◀──────────────┤
//                       CloudWatch Logs + metrics ◀─────┘
//   drone ──cmd/ack──▶ IoT rule ──▶ same Lambda ──▶ CommandLog (ack columns)

import { fileURLToPath } from 'node:url';
import { Aws, Duration, RemovalPolicy, Stack } from 'aws-cdk-lib';
import * as apigw from 'aws-cdk-lib/aws-apigatewayv2';
import { HttpUserPoolAuthorizer } from 'aws-cdk-lib/aws-apigatewayv2-authorizers';
import { HttpLambdaIntegration } from 'aws-cdk-lib/aws-apigatewayv2-integrations';
import * as cloudwatch from 'aws-cdk-lib/aws-cloudwatch';
import * as cognito from 'aws-cdk-lib/aws-cognito';
import * as dynamodb from 'aws-cdk-lib/aws-dynamodb';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as iot from 'aws-cdk-lib/aws-iot';
import * as lambda from 'aws-cdk-lib/aws-lambda';
import * as logs from 'aws-cdk-lib/aws-logs';
import { Construct } from 'constructs';
import { ROOT } from './iot-policies.ts';

export interface DroneControlProps {
  userPool: cognito.IUserPool;
  appClient: cognito.IUserPoolClient;
  incidentId: string;
  removalPolicy: RemovalPolicy;
}

export const LOG_GROUP_NAME = '/mercydrones/drone-control';
export const PILOT_GROUP = 'pilot';

export class DroneControl extends Construct {
  readonly api: apigw.HttpApi;
  readonly apiUrl: string;
  readonly commandLog: dynamodb.TableV2;
  readonly handler: lambda.Function;
  readonly dashboard: cloudwatch.Dashboard;

  constructor(scope: Construct, id: string, props: DroneControlProps) {
    super(scope, id);
    const stack = Stack.of(this);
    const iotArn = (resource: string) => `arn:${Aws.PARTITION}:iot:${Aws.REGION}:${Aws.ACCOUNT_ID}:${resource}`;

    // One row per command: droneId + commandId (an ISO timestamp prefix, so
    // newest-first is a plain reverse query). Rows expire after 30 days.
    this.commandLog = new dynamodb.TableV2(this, 'CommandLog', {
      partitionKey: { name: 'droneId', type: dynamodb.AttributeType.STRING },
      sortKey: { name: 'commandId', type: dynamodb.AttributeType.STRING },
      billing: dynamodb.Billing.onDemand(),
      timeToLiveAttribute: 'expiresAtEpoch',
      pointInTimeRecoverySpecification: { pointInTimeRecoveryEnabled: true },
      removalPolicy: props.removalPolicy,
    });

    const logGroup = new logs.LogGroup(this, 'Logs', {
      logGroupName: LOG_GROUP_NAME,
      retention: logs.RetentionDays.ONE_MONTH,
      removalPolicy: props.removalPolicy,
    });

    this.handler = new lambda.Function(this, 'Handler', {
      description: 'MercyDrones drone controller: validates, publishes and logs drone commands',
      runtime: lambda.Runtime.NODEJS_22_X,
      architecture: lambda.Architecture.ARM_64,
      memorySize: 256,
      timeout: Duration.seconds(10),
      code: lambda.Code.fromAsset(fileURLToPath(new URL('../lambda/drone-control', import.meta.url))),
      handler: 'handler.handler',
      logGroup,
      environment: {
        COMMAND_LOG_TABLE: this.commandLog.tableName,
        INCIDENT_ID: props.incidentId,
        PILOT_GROUP,
        KEEP_DAYS: '30',
      },
    });
    this.commandLog.grantReadWriteData(this.handler);
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({
        actions: ['iot:Publish'],
        resources: [iotArn(`topic/${ROOT}/*/drones/*/cmd`)],
      }),
    );
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({
        actions: ['iot:GetRetainedMessage'],
        resources: [iotArn(`topic/${ROOT}/*/drones/*/status`)],
      }),
    );
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({ actions: ['iot:GetThingShadow'], resources: [iotArn('thing/*')] }),
    );
    // Neither action supports resource-level permissions.
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({ actions: ['iot:ListThings', 'iot:DescribeEndpoint'], resources: ['*'] }),
    );

    // ------------------------------------------------------------- API

    const authorizer = new HttpUserPoolAuthorizer('CognitoAuthorizer', props.userPool, {
      userPoolClients: [props.appClient],
    });
    this.api = new apigw.HttpApi(this, 'Api', {
      description: 'MercyDrones drone controller',
      createDefaultStage: false,
      defaultAuthorizer: authorizer,
    });
    // A held stick sends ~4 requests/s per pilot. This caps a runaway client's bill.
    const stage = this.api.addStage('DefaultStage', {
      stageName: '$default',
      autoDeploy: true,
      throttle: { rateLimit: 25, burstLimit: 50 },
    });
    this.apiUrl = stage.url;

    const integration = new HttpLambdaIntegration('Lambda', this.handler);
    const route = (method: apigw.HttpMethod, path: string) =>
      this.api.addRoutes({ path, methods: [method], integration });
    route(apigw.HttpMethod.GET, '/drones');
    route(apigw.HttpMethod.GET, '/drones/{droneId}/commands');
    route(apigw.HttpMethod.POST, '/drones/{droneId}/commands');

    // ------------------------------------------------------------ acks

    const ackRule = new iot.CfnTopicRule(this, 'AckRule', {
      ruleName: `${stack.stackName.replace(/[^A-Za-z0-9_]/g, '_')}_command_acks`,
      topicRulePayload: {
        description: 'Records each drone ack against its command in CommandLog',
        awsIotSqlVersion: '2016-03-23',
        sql: `SELECT *, topic(4) AS ackDroneId FROM '${ROOT}/+/drones/+/cmd/ack'`,
        ruleDisabled: false,
        actions: [{ lambda: { functionArn: this.handler.functionArn } }],
      },
    });
    this.handler.addPermission('AllowAckRule', {
      principal: new iam.ServicePrincipal('iot.amazonaws.com'),
      sourceArn: ackRule.attrArn,
      sourceAccount: Aws.ACCOUNT_ID,
    });

    // ------------------------------------------------------- dashboard

    const search = (metric: string, dimension: string) =>
      new cloudwatch.MathExpression({
        expression: `SEARCH('{MercyDrones,${dimension}} MetricName="${metric}"', 'Sum', 60)`,
        period: Duration.minutes(1),
      });

    this.dashboard = new cloudwatch.Dashboard(this, 'Dashboard', {
      dashboardName: `${stack.stackName}-DroneControl`,
      defaultInterval: Duration.hours(1),
      widgets: [
        [
          new cloudwatch.TextWidget({
            width: 24,
            height: 2,
            markdown:
              '## MercyDrones drone controller\n' +
              `Every command from the app's controller, by type, and every ack from the drones. Raw entries: log group \`${LOG_GROUP_NAME}\`; ` +
              'MQTT: IoT Core → MQTT test client → subscribe to `mercy/#`.',
          }),
        ],
        [
          new cloudwatch.GraphWidget({
            title: 'Commands sent per minute, by type',
            width: 12,
            left: [search('CommandsSent', 'CommandType')],
            stacked: true,
          }),
          new cloudwatch.GraphWidget({
            title: 'Drone acks per minute, by result',
            width: 12,
            left: [search('CommandAcks', 'Result')],
            stacked: true,
          }),
        ],
        [
          new cloudwatch.LogQueryWidget({
            title: 'Latest commands',
            width: 24,
            height: 8,
            logGroupNames: [LOG_GROUP_NAME],
            queryLines: [
              'fields @timestamp, droneId, CommandType, summary, issuedByEmail, commandId',
              'filter event = "drone_command"',
              'sort @timestamp desc',
              'limit 50',
            ],
          }),
        ],
        [
          new cloudwatch.LogQueryWidget({
            title: 'Latest acks',
            width: 24,
            height: 6,
            logGroupNames: [LOG_GROUP_NAME],
            queryLines: [
              'fields @timestamp, droneId, Result, reason, commandId',
              'filter event = "drone_ack"',
              'sort @timestamp desc',
              'limit 50',
            ],
          }),
        ],
      ],
    });
    // The log group must exist before the dashboard's queries reference it.
    this.dashboard.node.addDependency(logGroup);
  }
}

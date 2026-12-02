// Incidents API: the shared incident and its clock, missions, the shared map,
// Alerts & log, and team management (roles and team codes). Routes are added
// to the drone controller's HTTP API, so the app signs in once for both, but
// run in their own Lambda (lambda/incidents/handler.mjs): this one can manage
// accounts but can't reach drones, and the drone Lambda can fly but can't
// change anyone's role.

import { fileURLToPath } from 'node:url';
import { Duration, RemovalPolicy } from 'aws-cdk-lib';
import * as apigw from 'aws-cdk-lib/aws-apigatewayv2';
import { HttpLambdaIntegration } from 'aws-cdk-lib/aws-apigatewayv2-integrations';
import * as cognito from 'aws-cdk-lib/aws-cognito';
import * as dynamodb from 'aws-cdk-lib/aws-dynamodb';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as lambda from 'aws-cdk-lib/aws-lambda';
import * as logs from 'aws-cdk-lib/aws-logs';
import { Construct } from 'constructs';

export const INCIDENTS_LOG_GROUP = '/mercydrones/incidents';

export interface IncidentsApiProps {
  api: apigw.HttpApi;
  userPool: cognito.IUserPool;
  incidents: dynamodb.ITableV2;
  missions: dynamodb.ITableV2;
  annotations: dynamodb.ITableV2;
  incidentLog: dynamodb.ITableV2;
  teamCodes: dynamodb.ITableV2;
  removalPolicy: RemovalPolicy;
}

/** Every route the incidents Lambda answers. */
export const INCIDENT_ROUTES: Array<[apigw.HttpMethod, string]> = [
  [apigw.HttpMethod.GET, '/me'],
  [apigw.HttpMethod.POST, '/me/join'],
  [apigw.HttpMethod.GET, '/incidents/active'],
  [apigw.HttpMethod.POST, '/incidents'],
  [apigw.HttpMethod.GET, '/incidents/{incidentId}'],
  [apigw.HttpMethod.POST, '/incidents/{incidentId}/close'],
  [apigw.HttpMethod.GET, '/incidents/{incidentId}/missions'],
  [apigw.HttpMethod.POST, '/missions'],
  [apigw.HttpMethod.POST, '/incidents/{incidentId}/missions/{missionId}/end'],
  [apigw.HttpMethod.GET, '/incidents/{incidentId}/annotations'],
  [apigw.HttpMethod.PUT, '/incidents/{incidentId}/annotations'],
  [apigw.HttpMethod.GET, '/incidents/{incidentId}/log'],
  [apigw.HttpMethod.POST, '/incidents/{incidentId}/log'],
  [apigw.HttpMethod.GET, '/team'],
  [apigw.HttpMethod.PUT, '/team/{username}/role'],
  [apigw.HttpMethod.GET, '/team/codes'],
  [apigw.HttpMethod.POST, '/team/codes'],
  [apigw.HttpMethod.DELETE, '/team/codes/{codeId}'],
];

export class IncidentsApi extends Construct {
  readonly handler: lambda.Function;

  constructor(scope: Construct, id: string, props: IncidentsApiProps) {
    super(scope, id);

    const logGroup = new logs.LogGroup(this, 'Logs', {
      logGroupName: INCIDENTS_LOG_GROUP,
      retention: logs.RetentionDays.ONE_MONTH,
      removalPolicy: props.removalPolicy,
    });

    this.handler = new lambda.Function(this, 'Handler', {
      description: 'MercyDrones incidents: incident clock, missions, shared map and log, team roles and codes',
      runtime: lambda.Runtime.NODEJS_22_X,
      architecture: lambda.Architecture.ARM_64,
      memorySize: 256,
      timeout: Duration.seconds(15),
      code: lambda.Code.fromAsset(fileURLToPath(new URL('../lambda', import.meta.url))),
      handler: 'incidents/handler.handler',
      logGroup,
      environment: {
        USER_POOL_ID: props.userPool.userPoolId,
        INCIDENTS_TABLE: props.incidents.tableName,
        MISSIONS_TABLE: props.missions.tableName,
        ANNOTATIONS_TABLE: props.annotations.tableName,
        LOG_TABLE: props.incidentLog.tableName,
        TEAM_CODES_TABLE: props.teamCodes.tableName,
      },
    });

    for (const table of [props.incidents, props.missions, props.annotations, props.incidentLog, props.teamCodes]) {
      table.grantReadWriteData(this.handler);
    }
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({
        actions: [
          'cognito-idp:AdminListGroupsForUser',
          'cognito-idp:AdminAddUserToGroup',
          'cognito-idp:AdminRemoveUserFromGroup',
          'cognito-idp:ListUsers',
          'cognito-idp:ListUsersInGroup',
        ],
        resources: [props.userPool.userPoolArn],
      }),
    );

    const integration = new HttpLambdaIntegration('IncidentsLambda', this.handler);
    for (const [method, path] of INCIDENT_ROUTES) props.api.addRoutes({ path, methods: [method], integration });
  }
}

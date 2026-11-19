// IoT and IAM permission documents, kept free of CDK constructs so the tests
// can check them directly. Topic layout is in docs/backend-plan.md §4.
//
// ARN resource kinds matter in AWS IoT and are easy to mix up:
//   iot:Publish, iot:RetainPublish, iot:Receive  -> topic/...
//   iot:Subscribe                                -> topicfilter/...
//   iot:Connect                                  -> client/...
// In these ARNs `*` matches any characters, including `/`.

/** Policy variable for the connecting drone. It only resolves when the MQTT
 *  client ID equals the thing name and the certificate is attached to that thing. */
export const THING = '${iot:Connection.Thing.ThingName}';

/** Policy variable for the Cognito identity ID of a signed-in responder. */
export const COGNITO_ID = '${cognito-identity.amazonaws.com:sub}';

/** Prefix of every MercyDrones topic. */
export const ROOT = 'mercy';

export interface ArnParts {
  partition: string;
  region: string;
  account: string;
}

export interface Statement {
  Effect: 'Allow';
  Action: string[];
  Resource: string[];
  Condition?: Record<string, Record<string, string>>;
}

export interface PolicyDocument {
  Version: '2012-10-17';
  Statement: Statement[];
}

const arn = (p: ArnParts, resource: string) =>
  `arn:${p.partition}:iot:${p.region}:${p.account}:${resource}`;

/** Permissions for one drone, scoped to its own topics and its own shadow. */
export function dronePolicy(p: ArnParts): PolicyDocument {
  const own = `${ROOT}/*/drones/${THING}`;
  const shadow = `$aws/things/${THING}/shadow/name/state`;
  return {
    Version: '2012-10-17',
    Statement: [
      {
        Effect: 'Allow',
        Action: ['iot:Connect'],
        Resource: [arn(p, `client/${THING}`)],
        Condition: { Bool: { 'iot:Connection.Thing.IsAttached': 'true' } },
      },
      {
        Effect: 'Allow',
        Action: ['iot:Publish'],
        Resource: [
          arn(p, `topic/${own}/telemetry`),
          arn(p, `topic/${own}/detections`),
          arn(p, `topic/${own}/status`),
          arn(p, `topic/${own}/cmd/ack`),
          arn(p, `topic/${shadow}/update`),
          arn(p, `topic/${shadow}/get`),
        ],
      },
      {
        // Status (and the Last Will on it) is retained so late joiners see it.
        // A retained publish needs iot:RetainPublish on top of iot:Publish.
        Effect: 'Allow',
        Action: ['iot:RetainPublish'],
        Resource: [arn(p, `topic/${own}/status`)],
      },
      {
        Effect: 'Allow',
        Action: ['iot:Subscribe'],
        Resource: [arn(p, `topicfilter/${own}/cmd`), arn(p, `topicfilter/${shadow}/*`)],
      },
      {
        Effect: 'Allow',
        Action: ['iot:Receive'],
        Resource: [arn(p, `topic/${own}/cmd`), arn(p, `topic/${shadow}/*`)],
      },
    ],
  };
}

/** Responder (app) permissions. With `canCommand`, also allows sending drone
 *  commands. Used both as the IAM role policy and, with `canCommand: true`, as
 *  the IoT policy attached to each Cognito identity: IoT Core requires both to
 *  allow an action, so the IAM role is what tells pilots from responders. */
export function appStatements(p: ArnParts, canCommand: boolean): Statement[] {
  const statements: Statement[] = [
    {
      // Client ID: app-<identityId>-<random>, unique per connection.
      Effect: 'Allow',
      Action: ['iot:Connect'],
      Resource: [arn(p, `client/app-${COGNITO_ID}-*`)],
    },
    {
      Effect: 'Allow',
      Action: ['iot:Subscribe'],
      Resource: [arn(p, `topicfilter/${ROOT}/*`)],
    },
    {
      Effect: 'Allow',
      Action: ['iot:Receive'],
      Resource: [arn(p, `topic/${ROOT}/*`)],
    },
    {
      // Last known drone state on app launch (HTTPS GetThingShadow).
      Effect: 'Allow',
      Action: ['iot:GetThingShadow'],
      Resource: [arn(p, 'thing/*')],
    },
  ];
  if (canCommand) {
    statements.push({
      Effect: 'Allow',
      Action: ['iot:Publish'],
      Resource: [arn(p, `topic/${ROOT}/*/drones/*/cmd`)],
    });
  }
  return statements;
}

export function appIotPolicy(p: ArnParts): PolicyDocument {
  return { Version: '2012-10-17', Statement: appStatements(p, true) };
}

/** Drone IDs become thing names, MQTT client IDs and topic levels, so they
 *  must not contain MQTT wildcards or separators. */
export const DRONE_ID_PATTERN = /^[A-Za-z0-9_-]{1,64}$/;

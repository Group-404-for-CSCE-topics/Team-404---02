// Removes one drone from AWS IoT Core: detaches and deletes its certificates,
// deletes the thing, and clears its retained status message.
//
//   npm run deregister-drone -- SIM-01 [--region us-west-2] [--incident default]
//
// Run this for every drone before `cdk destroy`: CloudFormation can't delete
// the drone policy while certificates are still attached to it.
// The local files in drone/certs/<droneId>/ are left alone; once this runs,
// the certificate in them no longer works.

import {
  DeleteCertificateCommand,
  DeleteThingCommand,
  DetachPolicyCommand,
  DetachThingPrincipalCommand,
  IoTClient,
  ListAttachedPoliciesCommand,
  ListThingPrincipalsCommand,
  ResourceNotFoundException,
  UpdateCertificateCommand,
} from '@aws-sdk/client-iot';
import { IoTDataPlaneClient, PublishCommand } from '@aws-sdk/client-iot-data-plane';
import { dataEndpoint, options, retry } from './common.ts';

const opts = options('Usage: npm run deregister-drone -- <droneId> [--region r] [--incident id]');
const iot = new IoTClient({ region: opts.region });

console.log(`Deregistering ${opts.droneId} in ${opts.region}…`);

let principals: string[] = [];
try {
  ({ principals = [] } = await iot.send(new ListThingPrincipalsCommand({ thingName: opts.droneId })));
} catch (error) {
  if (!(error instanceof ResourceNotFoundException)) throw error;
  console.log(`  no thing named ${opts.droneId}`);
}

for (const principal of principals) {
  const certificateId = principal.split('/').pop()!;
  await iot.send(new DetachThingPrincipalCommand({ thingName: opts.droneId, principal }));
  const { policies = [] } = await iot.send(new ListAttachedPoliciesCommand({ target: principal }));
  for (const { policyName } of policies) {
    await iot.send(new DetachPolicyCommand({ policyName, target: principal }));
  }
  await iot.send(new UpdateCertificateCommand({ certificateId, newStatus: 'INACTIVE' }));
  await retry('certificate delete', () => iot.send(new DeleteCertificateCommand({ certificateId })));
  console.log(`  deleted certificate ${certificateId.slice(0, 12)}…`);
}

if (principals.length > 0 || (await thingExists())) {
  await retry('thing delete', () => iot.send(new DeleteThingCommand({ thingName: opts.droneId })));
  console.log(`  deleted thing ${opts.droneId}`);
}

// An empty retained publish removes the retained message (and its storage charge).
const data = new IoTDataPlaneClient({ region: opts.region, endpoint: `https://${await dataEndpoint(iot)}` });
await data.send(
  new PublishCommand({ topic: `mercy/${opts.incident}/drones/${opts.droneId}/status`, retain: true, qos: 1 }),
);
console.log(`  cleared retained status on mercy/${opts.incident}/drones/${opts.droneId}/status`);
console.log('Done.');

async function thingExists() {
  try {
    await iot.send(new ListThingPrincipalsCommand({ thingName: opts.droneId }));
    return true;
  } catch (error) {
    if (error instanceof ResourceNotFoundException) return false;
    throw error;
  }
}

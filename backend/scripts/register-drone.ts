// Registers one drone with AWS IoT Core and saves its credentials locally.
//
//   npm run register-drone -- SIM-01 [--region us-west-2] [--stack MercyDrones] [--out ../drone/certs]
//
// Creates the IoT thing, a new certificate + private key, attaches the
// stack's drone policy, and writes to <out>/<droneId>/:
//   certificate.pem.crt   private.pem.key (mode 600)   config.json
// AWS hands out the private key exactly once, so it is written to disk before
// anything else can fail. Copy that folder to the drone's companion computer.
// Never commit it (drone/certs/ is git-ignored).

import { chmod, mkdir, stat, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import {
  AttachPolicyCommand,
  AttachThingPrincipalCommand,
  CreateKeysAndCertificateCommand,
  CreateThingCommand,
  IoTClient,
  ListThingPrincipalsCommand,
} from '@aws-sdk/client-iot';
import { dataEndpoint, options } from './common.ts';

const opts = options('Usage: npm run register-drone -- <droneId> [--region r] [--stack name] [--out dir]');
const iot = new IoTClient({ region: opts.region });
const dir = join(opts.out, opts.droneId);
const policyName = `${opts.stack}-drone`;

if (await stat(join(dir, 'private.pem.key')).catch(() => null)) {
  console.error(`${dir} already has a private key. Run deregister-drone first, or move that folder.`);
  process.exit(1);
}

console.log(`Registering ${opts.droneId} in ${opts.region}…`);
await iot.send(new CreateThingCommand({ thingName: opts.droneId }));

const { principals = [] } = await iot.send(new ListThingPrincipalsCommand({ thingName: opts.droneId }));
if (principals.length > 0) {
  console.error(`${opts.droneId} already has a certificate attached. Run deregister-drone first.`);
  process.exit(1);
}

const endpoint = await dataEndpoint(iot);
const cert = await iot.send(new CreateKeysAndCertificateCommand({ setAsActive: true }));
if (!cert.certificateArn || !cert.certificatePem || !cert.keyPair?.PrivateKey) {
  throw new Error('IoT Core returned an incomplete certificate');
}

await mkdir(dir, { recursive: true, mode: 0o700 });
await writeFile(join(dir, 'private.pem.key'), cert.keyPair.PrivateKey, { mode: 0o600 });
await chmod(join(dir, 'private.pem.key'), 0o600); // in case the file already existed with other modes
await writeFile(join(dir, 'certificate.pem.crt'), cert.certificatePem);
await writeFile(
  join(dir, 'config.json'),
  JSON.stringify(
    {
      droneId: opts.droneId,
      endpoint,
      region: opts.region,
      incidentId: opts.incident,
      certificateId: cert.certificateId,
    },
    null,
    2,
  ) + '\n',
);
console.log(`  saved credentials to ${dir}`);

await iot.send(new AttachPolicyCommand({ policyName, target: cert.certificateArn }));
await iot.send(new AttachThingPrincipalCommand({ thingName: opts.droneId, principal: cert.certificateArn }));

console.log(`Done. ${opts.droneId} can connect to ${endpoint} with client ID "${opts.droneId}".`);

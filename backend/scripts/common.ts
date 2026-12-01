import { parseArgs } from 'node:util';
import { DescribeEndpointCommand, IoTClient } from '@aws-sdk/client-iot';
import { DRONE_ID_PATTERN } from '../lib/iot-policies.ts';

export interface Options {
  droneId: string;
  region: string;
  stack: string;
  out: string;
  incident: string;
}

/** Shared CLI parsing for the register/deregister scripts. */
export function options(usage: string): Options {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      region: { type: 'string', default: process.env.AWS_REGION ?? 'us-west-2' },
      stack: { type: 'string', default: 'MercyDrones' },
      out: { type: 'string', default: new URL('../../drone/certs', import.meta.url).pathname },
      incident: { type: 'string', default: 'default' },
    },
  });
  const droneId = positionals[0];
  if (!droneId || !DRONE_ID_PATTERN.test(droneId)) {
    console.error(usage);
    console.error('Drone IDs use letters, digits, - and _ only (max 64), e.g. SIM-01 or MD-01.');
    process.exit(2);
  }
  return { droneId, ...values } as Options;
}

/** The account's ATS data endpoint, e.g. abc123-ats.iot.us-west-2.amazonaws.com */
export async function dataEndpoint(iot: IoTClient): Promise<string> {
  const { endpointAddress } = await iot.send(new DescribeEndpointCommand({ endpointType: 'iot:Data-ATS' }));
  if (!endpointAddress) throw new Error('IoT Core returned no data endpoint');
  return endpointAddress;
}

/** AWS calls right after a detach can still see the old attachment for a few seconds. */
export async function retry<T>(what: string, fn: () => Promise<T>, attempts = 6): Promise<T> {
  for (let i = 1; ; i++) {
    try {
      return await fn();
    } catch (error) {
      if (i >= attempts) throw error;
      console.log(`  ${what} not ready yet, retrying (${i}/${attempts - 1})…`);
      await new Promise((resolve) => setTimeout(resolve, 1000 * 2 ** (i - 1)));
    }
  }
}

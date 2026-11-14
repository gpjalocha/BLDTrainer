import type { CubeDriverDescriptor } from './drivers/types';
import { ganDescriptor } from './drivers/gan';
import { giikerDescriptor } from './drivers/giiker';
import { goCubeDescriptor } from './drivers/goCube';
import { moyuDescriptor } from './drivers/moyu';
import { moyuMHCDescriptor } from './drivers/moyuMHC';
import { qiyiDescriptor } from './drivers/qiyi';
import type { ScanOptions } from './transport';

/**
 * The driver registry — add a cube brand by writing a `CubeDriver` and appending its descriptor
 * here. A driver is picked purely from the BLE device-name prefix when connecting.
 *
 * Order matters only for prefix ambiguity: `descriptorForName` takes the first match, and the
 * Giiker "Gi" prefix is short enough to shadow a longer one, so more specific prefixes must
 * come first.
 *
 * Only the Moyu v10 has been verified against real hardware, in either the Swift app or here.
 * The other five are careful ports of cstimer's reference implementations, cross-checked by
 * reading — treat them as unverified until someone connects one.
 */
export const REGISTERED_DRIVERS: readonly CubeDriverDescriptor[] = [
  moyuDescriptor,
  ganDescriptor,
  goCubeDescriptor,
  moyuMHCDescriptor,
  qiyiDescriptor,
  giikerDescriptor,
];

export function descriptorForName(name: string | null | undefined): CubeDriverDescriptor | null {
  if (!name) return null;
  const upper = name.toUpperCase();
  return REGISTERED_DRIVERS.find((d) => d.namePrefixes.some((p) => upper.startsWith(p.toUpperCase()))) ?? null;
}

/** Scan options covering every registered driver, for the transport's chooser or scan. */
export function scanOptionsForAllDrivers(timeoutMs = 30_000): ScanOptions {
  const namePrefixes = new Set<string>();
  const optionalServices = new Set<string>();
  const manufacturerCompanyIds = new Set<number>();
  for (const d of REGISTERED_DRIVERS) {
    for (const p of d.namePrefixes) namePrefixes.add(p);
    for (const s of d.serviceUUIDs) optionalServices.add(s);
    for (const id of d.manufacturerCompanyIds) manufacturerCompanyIds.add(id);
  }
  return {
    namePrefixes: [...namePrefixes],
    optionalServices: [...optionalServices],
    manufacturerCompanyIds: [...manufacturerCompanyIds],
    timeoutMs,
  };
}

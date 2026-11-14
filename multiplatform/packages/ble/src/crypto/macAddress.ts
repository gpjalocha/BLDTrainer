/**
 * MAC parsing / formatting, ported from `AESHelper` in `BLDTrainer/Services/AESHelper.swift`.
 *
 * Note the platform split this whole module exists to paper over: iOS never exposes a
 * peripheral's Bluetooth MAC and neither does Web Bluetooth, but Android does. See
 * `CubeTransport.DiscoveredDevice.mac` — when that is populated the guessing below is skipped
 * entirely, which is the single biggest reliability win the Android build gets for free.
 */

const HEX = /^[0-9a-fA-F]$/;

/** Parse "cf:30:16:02:1f:b0", "cf-30-...", or 12 bare hex digits (any case) into 6 bytes. */
export function parseMAC(mac: string): number[] | null {
  const digits = [...mac].filter((c) => HEX.test(c));
  if (digits.length !== 12) return null;
  // Reject anything with characters that are neither hex nor an accepted separator, so a
  // typo'd string fails here rather than silently parsing as a different MAC.
  const nonSeparator = [...mac].filter((c) => !':-. '.includes(c));
  if (nonSeparator.length !== 12) return null;
  const bytes: number[] = [];
  for (let i = 0; i < 12; i += 2) {
    bytes.push(parseInt(digits[i] + digits[i + 1], 16));
  }
  return bytes;
}

/** The canonical `aa:bb:cc:dd:ee:ff` spelling of any accepted form, or null. */
export function normalizedMAC(mac: string): string | null {
  const bytes = parseMAC(mac);
  if (!bytes) return null;
  return formatMAC(bytes);
}

export function formatMAC(bytes: ArrayLike<number>): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join(':');
}

/**
 * The MAC a cube advertises in its manufacturer data, if the blob is shaped like one: the
 * trailing 6 bytes, little-endian.
 *
 * `data` must INCLUDE the 2-byte company identifier, matching what CoreBluetooth hands over.
 * Web Bluetooth strips the company id into the map key instead, so the Web Bluetooth transport
 * re-prepends it before calling this — keeping one layout for every platform.
 *
 * Best-effort by nature: a cube shipping more than its own manufacturer-data structure can
 * produce a MAC-shaped read of the wrong bytes. Callers must treat the result as a candidate
 * to be proven, never as fact.
 */
export function macFromManufacturerData(data: Uint8Array): string | null {
  if (data.length < 8) return null; // 2-byte company id + at least the 6 MAC bytes
  const mac: number[] = [];
  for (let i = 0; i < 6; i++) mac.push(data[data.length - 1 - i]);
  return formatMAC(mac);
}

/**
 * The first four MAC bytes are NOT known — an assumption verified against exactly one cube.
 * cstimer uses `CF:30:16:00` for the same name pattern, and a beta tester's cube matched
 * neither. The name-derived MAC is a LAST RESORT; see `MoyuCubeDriver` candidate ordering.
 */
export const MOYU_MAC_PREFIX = 'cf:30:16:00';

/**
 * Every 4-byte prefix to fall back to when neither the advertisement, the platform, nor the
 * user supplied a MAC. Deliberately short: on this hardware a candidate is only really tested
 * by encrypting the handshake with it, and every wrong one puts an arbitrary opcode on a cube
 * reported to be brickable. Widen only with a reason, never into a sweep of all 256.
 */
export const MOYU_MAC_PREFIX_CANDIDATES = ['cf:30:16:01', 'cf:30:16:00', 'cf:30:16:02'];

/**
 * The last two MAC bytes, which the device name does carry: "WCU_MY32_1FB0" -> "1f:b0".
 * The four characters are validated as hex (cstimer matches `^WCU_MY32_[0-9A-F]{4}$`).
 */
export function moyuMACSuffixFromDeviceName(name: string): string | null {
  const prefix = 'WCU_MY32_';
  if (!name.startsWith(prefix)) return null;
  const suffix = name.slice(prefix.length);
  if (suffix.length !== 4 || ![...suffix].every((c) => HEX.test(c))) return null;
  return `${suffix.slice(0, 2).toLowerCase()}:${suffix.slice(2).toLowerCase()}`;
}

export function macFromDeviceName(name: string, prefix = MOYU_MAC_PREFIX): string | null {
  const suffix = moyuMACSuffixFromDeviceName(name);
  return suffix ? `${prefix}:${suffix}` : null;
}

/** Name-derived candidates, best guess first, deduplicated. */
export function moyuMACCandidates(deviceName: string, activePrefix = MOYU_MAC_PREFIX): string[] {
  const suffix = moyuMACSuffixFromDeviceName(deviceName);
  if (!suffix) return [];
  const macs = [`${activePrefix}:${suffix}`];
  for (const prefix of MOYU_MAC_PREFIX_CANDIDATES) {
    const mac = `${prefix}:${suffix}`;
    if (!macs.includes(mac)) macs.push(mac);
  }
  return macs;
}

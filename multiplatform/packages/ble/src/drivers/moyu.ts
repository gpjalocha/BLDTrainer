/**
 * Moyu Weilong AI v10 ("WCU_MY32_..." BLE name) — port of
 * `BLDTrainer/Services/CubeDrivers/MoyuCubeDriver.swift`.
 *
 * The whole shape of this driver exists because the cube's AES key is derived from its
 * Bluetooth MAC, and until now no platform the app ran on exposed one. That changes here:
 * on Android `DriverContext.platformMAC` is the real MAC, so the candidate list collapses to
 * one measured entry and the discovery machinery below never has to run. It is kept intact
 * because the web build and the iOS build still need every bit of it.
 *
 * Invariants worth not breaking (each was a real, shipped bug — see CLAUDE.md):
 *
 *  - The key gate fails OPEN for reading and CLOSED for writing. Parsing a packet cannot hurt
 *    the cube; writing a packet encrypted with a wrong key hands it an arbitrary opcode, and
 *    this hardware is reported to be brickable through that channel.
 *  - The handshake is what starts move reporting — this cube does NOT stream unprompted.
 *    Withholding it until the key was proven produced a cube that connected and stayed mute
 *    forever, because the only remaining oracle was packets it would never send.
 *  - The handshake goes out after the subscription is confirmed, not straight after requesting
 *    it: a reply landing before the subscription takes effect is delivered to nobody, and the
 *    reply that is lost is the one anchoring the move counter.
 *  - An invalid-slot move packet must NOT advance `prevMoveCnt`, and that check runs before the
 *    first-packet baseline anchor. Otherwise a cube whose buffer fills gradually loses its
 *    first turns.
 *  - The confirmation oracle tests payload STRUCTURE, never a bare packet type: a type byte
 *    matches noise about once in 85 packets, and a cube streaming gyro telemetry sends
 *    thousands.
 */

import {
  MoyuCipher,
  extractBits,
  hex,
} from '../crypto/moyuCipher';
import {
  macFromManufacturerData,
  moyuMACCandidates,
  normalizedMAC,
} from '../crypto/macAddress';
import { uuidsEqual, type TransportService } from '../transport';
import {
  TimerSet,
  type CubeDriver,
  type CubeDriverDelegate,
  type CubeDriverDescriptor,
  type DriverContext,
} from './types';

const SERVICE_UUID = '0783b03e-7735-b5a0-1760-a305d2795cb0';
const READ_CHAR_UUID = '0783b03e-7735-b5a0-1760-a305d2795cb1';
const WRITE_CHAR_UUID = '0783b03e-7735-b5a0-1760-a305d2795cb2';

/** Gap between the three requests within one handshake attempt. */
const HANDSHAKE_GAP_MS = 200;
/** How long to wait for a packet before re-sending the whole handshake. */
const HANDSHAKE_RETRY_INTERVAL_MS = 1000;
/** Attempts before giving up and asking for the MAC. */
const HANDSHAKE_MAX_ATTEMPTS = 6;
/** How long to wait for the subscription to be confirmed before handshaking anyway. */
const NOTIFY_CONFIRMATION_TIMEOUT_MS = 2000;
/** How long after subscribing to report that the cube has sent nothing at all. */
const SILENCE_WATCHDOG_DELAY_MS = 2000;
/** Noise packets to tolerate before saying so in the log. */
const UNCONFIRMED_WARNING_THRESHOLD = 20;

const GYRO_DISABLE_GRACE_MS = 2000;

interface KeyCandidate {
  mac: string;
  cipher: MoyuCipher;
  /** Where this candidate came from, for the log — a measured MAC reads very differently to a guess. */
  source: 'stored' | 'platform' | 'advertised' | 'name';
  /** The last structurally-valid move packet this candidate saw, for the pair check. */
  lastMovePacket?: { moveCnt: number; slots: number[] };
}

type Verdict = { kind: 'confirmed'; reason: string } | { kind: 'plausible' } | { kind: 'noise' };

export class MoyuCubeDriver implements CubeDriver {
  readonly supportsGyro = true;
  /**
   * Only the last two MAC bytes are actually known from the device name; the other four are
   * guessed. A beta tester's cube matched no guess, so manual entry is a genuine escape hatch,
   * not a convenience.
   */
  readonly usesManualMAC = true;

  private context: DriverContext | null = null;
  private delegate: CubeDriverDelegate | null = null;
  private readonly timers = new TimerSet();

  private deviceName: string | null = null;
  private manualMAC: string | null = null;
  private advertisedMAC: string | null = null;

  private cipher: MoyuCipher | null = null;
  private activeMAC = '';
  private keyInitialized = false;

  private keyConfirmed = false;
  private unconfirmedPacketCount = 0;
  private didWarnUnconfirmed = false;
  private didRequestManualMAC = false;
  private candidates: KeyCandidate[] = [];

  private packetsReceived = 0;
  private didSendInitialRequests = false;
  private handshakeAttempts = 0;
  private handshakeAttemptLimit = HANDSHAKE_MAX_ATTEMPTS;
  private subscribed = false;

  private prevMoveCnt = -1;
  /** Local mirror of the hardware's 5-slot rolling buffer; [0] = most recent. */
  private localHwBuffer: number[] = [-1, -1, -1, -1, -1];

  private gyroDisableRequestedAt: number | null = null;
  private hasPromptedGyro = false;
  private gyroUserControlled = false;
  private gyroEnabled = false;

  // MARK: - Setup

  attach(context: DriverContext, delegate: CubeDriverDelegate): void {
    this.context = context;
    this.delegate = delegate;
    if (context.device.name) this.deviceName = context.device.name;
    if (context.device.manufacturerData) {
      this.setAdvertisementManufacturerData(context.device.manufacturerData);
    }
    this.initKeys();
  }

  private log(message: string): void {
    this.delegate?.log(message);
  }

  setDeviceName(name: string): void {
    this.deviceName = name;
    this.initKeys();
  }

  /**
   * The cube's real MAC straight out of its advertisement — the same six bytes cstimer reads,
   * and the only source that is measured rather than guessed on platforms without a real MAC.
   */
  setAdvertisementManufacturerData(data: Uint8Array | undefined): void {
    if (!data) return;
    const mac = macFromManufacturerData(data);
    if (!mac) {
      this.log(
        `Advertisement manufacturer data is ${data.length} bytes — too short to carry a MAC; ` +
        'falling back to the device name',
      );
      return;
    }
    this.advertisedMAC = mac;
    this.log(`Advertised MAC ${mac} (from manufacturer data ${hex(data)})`);
    this.initKeys();
  }

  setStoredMAC(mac: string | null): void {
    if (!mac) return;
    const normalized = normalizedMAC(mac);
    if (!normalized) return;
    this.manualMAC = normalized;
    this.log(`Using stored MAC ${normalized}`);
    this.initKeys();
  }

  /**
   * The user typed a MAC while connected. Re-key immediately and start the connection over.
   *
   * This does NOT bypass the confirmation gate: a typed MAC is a claim, and the brick risk is
   * identical whether the wrong key was guessed or typed. If the oracle then proves a
   * different candidate, that one wins — it is evidence, and the typed value is not.
   */
  provideManualMAC(mac: string): void {
    const normalized = normalizedMAC(mac);
    if (!normalized) {
      this.log(`⚠️ Could not parse MAC '${mac}' — expected aa:bb:cc:dd:ee:ff`);
      return;
    }
    this.manualMAC = normalized;
    this.keyConfirmed = false;
    this.unconfirmedPacketCount = 0;
    this.didWarnUnconfirmed = false;
    // A typed MAC that turns out wrong should be able to raise the prompt again — the user has
    // just demonstrated they can act on it.
    this.didRequestManualMAC = false;
    this.prevMoveCnt = -1;
    this.localHwBuffer = [-1, -1, -1, -1, -1];
    this.initKeys();
    this.log(`→ Re-keyed from manually entered MAC ${normalized}`);
    this.didSendInitialRequests = false;
    void this.sendInitialRequests();
  }

  /**
   * Builds the candidate list, best evidence first:
   *
   *  1. a MAC the user typed or that was proven on a previous connection;
   *  2. the MAC the PLATFORM reports (Android) — measured fact, and the reason the Android
   *     build effectively skips this whole subsystem;
   *  3. the MAC the cube advertised — measured, but best-effort, since more than one
   *     manufacturer-data structure can be concatenated into the blob;
   *  4. the name-derived guesses, which are the last resort they always were.
   */
  private initKeys(): void {
    const platformMAC = this.context?.platformMAC ? normalizedMAC(this.context.platformMAC) : null;

    const sources: Array<{ mac: string | null; source: KeyCandidate['source'] }> = [
      { mac: this.manualMAC, source: 'stored' },
      { mac: platformMAC, source: 'platform' },
      { mac: this.advertisedMAC, source: 'advertised' },
    ];
    for (const mac of this.deviceName ? moyuMACCandidates(this.deviceName) : []) {
      sources.push({ mac, source: 'name' });
    }

    const seen = new Set<string>();
    const candidates: KeyCandidate[] = [];
    for (const { mac, source } of sources) {
      if (!mac || seen.has(mac)) continue;
      seen.add(mac);
      const cipher = MoyuCipher.fromMAC(mac);
      if (!cipher) {
        this.log(`⚠️ MAC parse failed for '${mac}'`);
        continue;
      }
      candidates.push({ mac, cipher, source });
    }

    if (candidates.length === 0) {
      this.log(
        `⚠️ Cannot derive a MAC for '${this.deviceName ?? '?'}' (expected WCU_MY32_XXYY), the ` +
        'advertisement carried none, the platform reports none, and none was entered manually — ' +
        'enter one with "Enter Cube MAC Manually"',
      );
      return;
    }

    this.candidates = candidates;
    // Every candidate gets a turn at encrypting the handshake, so the retry budget must reach
    // the last one.
    this.handshakeAttemptLimit = Math.max(HANDSHAKE_MAX_ATTEMPTS, candidates.length);
    this.useCandidate(0);
    this.keyInitialized = true;

    const lead = candidates[0];
    this.log(
      `AES key initialised from ${lead.source} MAC ${lead.mac} ` +
      `(key ${hex(lead.cipher.key)}, iv ${hex(lead.cipher.iv)})` +
      (candidates.length > 1
        ? `; also trying ${candidates.slice(1).map((c) => `${c.mac} (${c.source})`).join(', ')}`
        : ' — no other candidates needed'),
    );
  }

  /** Make a candidate the ACTIVE key: the one packets dispatch with and writes encrypt with. */
  private useCandidate(index: number): void {
    const c = this.candidates[index];
    if (!c) return;
    this.cipher = c.cipher;
    this.activeMAC = c.mac;
  }

  // MARK: - Connection

  async start(services: TransportService[]): Promise<void> {
    const context = this.context;
    if (!context) throw new Error('MoyuCubeDriver.start called before attach');

    const service = services.find((s) => uuidsEqual(s.uuid, SERVICE_UUID));
    if (!service) {
      this.log('⚠️ Moyu service not found on this peripheral');
      return;
    }
    this.log('✓ Found Moyu service');

    const readChar = service.characteristics.find((c) => uuidsEqual(c.characteristic, READ_CHAR_UUID));
    const writeChar = service.characteristics.find((c) => uuidsEqual(c.characteristic, WRITE_CHAR_UUID));
    if (readChar) {
      this.log(`✓ readChar found — notify ${readChar.properties.notify}, indicate ${readChar.properties.indicate}`);
    }
    if (writeChar) {
      this.log(`✓ writeChar found — write ${writeChar.properties.write}, writeNR ${writeChar.properties.writeWithoutResponse}`);
    }
    if (!readChar) {
      this.log('⚠️ readCharacteristic not found!');
      await this.sendInitialRequests();
      return;
    }

    this.startSilenceWatchdog();

    // The handshake waits for the subscription to actually be in effect. `subscribe` resolves
    // after the CCCD round trip; if that never resolves, the timeout below sends anyway — an
    // unanswered handshake is a worse failure than an early one.
    this.timers.after(NOTIFY_CONFIRMATION_TIMEOUT_MS, () => {
      if (this.didSendInitialRequests) return;
      this.log(
        `⚠️ Notifications not confirmed after ${NOTIFY_CONFIRMATION_TIMEOUT_MS / 1000}s — ` +
        'sending the handshake anyway',
      );
      void this.sendInitialRequests();
    });

    this.log('→ Subscribing to notifications…');
    await context.subscribe(SERVICE_UUID, READ_CHAR_UUID, (value) => this.parsePacket(value));
    this.subscribed = true;
    await this.sendInitialRequests();
  }

  /**
   * Says so in the log if the cube has sent nothing a few seconds after subscribing.
   *
   * "Connects, then reports no moves" is this app's likeliest field failure and it has two
   * causes that otherwise look identical in a log: the cube is streaming packets nobody can
   * decrypt, or it is streaming nothing at all. Only the second produces a silent log, which
   * reads exactly like a log that was simply cut short.
   */
  private startSilenceWatchdog(): void {
    const deadlineMs =
      NOTIFY_CONFIRMATION_TIMEOUT_MS +
      this.handshakeAttemptLimit * HANDSHAKE_RETRY_INTERVAL_MS +
      SILENCE_WATCHDOG_DELAY_MS;

    this.timers.after(deadlineMs, () => {
      const seconds = Math.round(deadlineMs / 1000);
      if (this.packetsReceived > 0) {
        this.log(
          `${this.packetsReceived} packets received in the first ${seconds}s` +
          (this.keyConfirmed ? '' : ' — key still unconfirmed'),
        );
        return;
      }
      this.log(
        `⚠️ No packets at all ${seconds}s after subscribing` +
        (this.didSendInitialRequests
          ? ', and the cube answered no handshake attempt under any candidate MAC'
          : ' (handshake was never sent)') +
        '. Nothing has been decrypted, so nothing here points at a wrong key directly — but on ' +
        'this hardware it is still the likeliest cause, because the cube reports nothing until ' +
        'it receives a handshake it can decrypt.',
      );
    });
  }

  /**
   * The connect handshake, sent BEFORE the key is confirmed — three fixed opcodes.
   *
   * Withholding these until the key was proven looked free and was not: the type-163 reply is
   * what anchors `prevMoveCnt` without consuming a real move, and, worse, it is circular — the
   * only remaining oracle is packets the cube sends unprompted, and this cube sends none.
   * Sending them unconditionally bounds what a wrong key can put on the wire to three constant
   * opcodes per candidate, which is the part of the protection worth having.
   */
  private async sendInitialRequests(): Promise<void> {
    if (this.didSendInitialRequests) return;
    this.didSendInitialRequests = true;
    this.handshakeAttempts = 0;
    await this.attemptHandshake();
  }

  /**
   * Send the three requests, then schedule again if the cube is still silent — each attempt
   * encrypted with the NEXT candidate key.
   *
   * The rotation is the active half of key discovery and the half that matters: a passive
   * oracle cannot find a key on a cube that reports nothing until it is spoken to
   * intelligibly. The cost is bounded — three constant opcodes per candidate, stopping the
   * instant the cube answers — which is exactly why the candidate list must stay short.
   */
  private async attemptHandshake(): Promise<void> {
    if (!this.context) return;

    // Any packet means the cube is talking, so the RETRIES stop. The first attempt of a round
    // always goes out: `adoptCandidate` and `provideManualMAC` start a fresh round precisely
    // when packets are already flowing under a key the cube cannot read.
    if (this.handshakeAttempts > 0 && this.packetsReceived > 0) return;

    if (this.handshakeAttempts >= this.handshakeAttemptLimit) {
      this.handshakeExhausted();
      return;
    }

    // Next candidate's turn. Skipped once the key is proven — a re-send after `adoptCandidate`
    // must use the key just established, not walk past it.
    if (!this.keyConfirmed && this.candidates.length > 0) {
      this.useCandidate(this.handshakeAttempts % this.candidates.length);
    }
    this.handshakeAttempts += 1;
    if (this.handshakeAttempts > 1) {
      this.log(`→ Handshake attempt ${this.handshakeAttempts} with MAC ${this.activeMAC} — no packets yet`);
    }

    const opcodes = [161, 163, 164];
    await this.sendSimpleRequest(opcodes[0], false);
    for (let i = 1; i < opcodes.length; i++) {
      this.timers.after(i * HANDSHAKE_GAP_MS, () => {
        void this.sendSimpleRequest(opcodes[i], false);
      });
    }
    this.timers.after(HANDSHAKE_RETRY_INTERVAL_MS, () => {
      void this.attemptHandshake();
    });
  }

  /**
   * Every candidate has been spoken to and the cube has said nothing. On this hardware that is
   * a key problem until proven otherwise, so ask for the MAC rather than leaving the user with
   * a cube that connects and does nothing.
   */
  private handshakeExhausted(): void {
    this.log(
      `⚠️ Cube answered none of ${this.handshakeAttemptLimit} handshake attempts, across every ` +
      `candidate MAC (${this.candidates.map((c) => c.mac).join(', ')}), and has sent nothing. ` +
      "This cube's MAC is none of them: it will not report moves until it receives a handshake " +
      'it can decrypt.',
    );
    this.requestManualMAC();
  }

  private requestManualMAC(): void {
    if (this.didRequestManualMAC) return;
    this.didRequestManualMAC = true;
    this.delegate?.needsManualMAC(this.advertisedMAC ?? this.candidates[0]?.mac ?? null);
  }

  // MARK: - Sending

  /** Returns whether the request actually went out — the gyro toggle must not mirror a suppressed write. */
  private async sendRequest(req: number[], requiresConfirmedKey = true): Promise<boolean> {
    // Single choke point for every write. An unconfirmed key means the cube would receive a
    // random opcode with random arguments, so nothing goes out. The connect handshake is the
    // one exception and passes `requiresConfirmedKey: false`.
    if (!this.keyConfirmed && requiresConfirmedKey) {
      this.log(
        `⚠️ Write suppressed — AES key not confirmed for this cube; would have sent opcode ` +
        `0x${hex([req[0]])} plain ${hex(req)}`,
      );
      return false;
    }
    const cipher = this.cipher;
    const context = this.context;
    if (!cipher || !context) return false;

    const encrypted = cipher.encrypt(req);
    if (!encrypted) {
      this.log('⚠️ sendRequest: encryption failed');
      return false;
    }

    // Both forms are logged because only the pair identifies the key actually used: the
    // plaintext is a constant, the ciphertext is entirely a function of the derived key/iv.
    this.log(
      `→ write opcode 0x${hex([req[0]])} plain ${hex(req)} enc ${hex(encrypted)} ` +
      `[mac ${this.activeMAC}, key ${hex(cipher.key)}, iv ${hex(cipher.iv)}, confirmed ${this.keyConfirmed}]`,
    );

    try {
      await context.write(SERVICE_UUID, WRITE_CHAR_UUID, encrypted, true);
      return true;
    } catch (err) {
      this.log(`⚠️ write failed: ${err instanceof Error ? err.message : String(err)}`);
      return false;
    }
  }

  private sendSimpleRequest(opcode: number, requiresConfirmedKey = true): Promise<boolean> {
    const req = new Array<number>(20).fill(0);
    req[0] = opcode;
    return this.sendRequest(req, requiresConfirmedKey);
  }

  requestBattery(): void {
    void this.sendSimpleRequest(164);
  }

  setGyroscopeEnabled(enabled: boolean): void {
    const req = new Array<number>(20).fill(0);
    req[0] = 0xac;
    req[2] = enabled ? 1 : 0;
    void this.sendRequest(req).then((sent) => {
      // The cube has no "gyro disabled" acknowledgement, so this state is optimistic — but only
      // if the request actually left. A suppressed write must not leave the UI claiming the
      // gyroscope was turned off.
      if (!sent) return;
      this.gyroEnabled = enabled;
      this.gyroUserControlled = true;
      this.gyroDisableRequestedAt = enabled ? null : Date.now();
      this.delegate?.didUpdateGyroEnabled(enabled);
      this.log(`→ setGyroscopeEnabled(${enabled})`);
    });
  }

  // MARK: - Packet parsing

  parsePacket(raw: Uint8Array | number[]): void {
    const rawBytes = raw instanceof Uint8Array ? raw : Uint8Array.from(raw);
    this.packetsReceived += 1;

    if (!this.keyInitialized || !this.cipher) {
      this.log('⚠️ Packet received but key not initialised');
      return;
    }

    // Discovery runs BEFORE the dispatch decrypt, so the packet that proves a candidate is
    // itself decoded with the key it proved rather than the guess it just replaced.
    if (!this.keyConfirmed) this.runKeyDiscovery(rawBytes);

    const bytes = this.cipher.decrypt(rawBytes);
    if (!bytes) {
      this.log(`⚠️ Decryption failed for ${rawBytes.length}-byte packet`);
      return;
    }

    if (this.delegate?.verboseLogging) {
      this.log(`Moyu raw (encrypted): ${hex(rawBytes)}`);
    }

    const msgType = extractBits(bytes, 0, 8);
    switch (msgType) {
      case 161: {
        const info = parseCubeInfo(bytes);
        this.log(
          `← CubeInfo: name '${info.name}' hardware ${info.hardwareVersion} software ${info.softwareVersion}`,
        );
        break;
      }
      case 163: {
        if (this.prevMoveCnt === -1) {
          this.prevMoveCnt = extractBits(bytes, 152, 8);
          this.log(`← CubeStatus received, baseline moveCnt=${this.prevMoveCnt}`);
        } else {
          this.log('← CubeStatus received');
        }
        if (this.delegate?.verboseLogging) {
          this.log(`  facelets: ${faceletValues(bytes).join('')}`);
        }
        break;
      }
      case 164: {
        const batteryLevel = extractBits(bytes, 8, 8);
        this.delegate?.didUpdateBattery(batteryLevel);
        this.log(`← Battery ${batteryLevel}%`);
        break;
      }
      case 165:
        this.handleMovePacket(bytes);
        break;
      case 171: { // 0xAB — sent while the gyroscope is enabled
        const requestedAt = this.gyroDisableRequestedAt;
        if (requestedAt !== null && Date.now() - requestedAt < GYRO_DISABLE_GRACE_MS) {
          this.log('← Gyroscope active (0xAB) — ignored, disable in grace period');
          break;
        }
        if (!this.gyroEnabled) {
          this.gyroEnabled = true;
          this.delegate?.didUpdateGyroEnabled(true);
        }
        if (this.delegate?.verboseLogging) this.log('← Gyroscope active (0xAB)');
        // Answering the prompt writes to the cube, so it waits for the key like every other
        // write. `hasPromptedGyro` stays false until the prompt is actually shown.
        if (!this.hasPromptedGyro && !this.gyroUserControlled && this.keyConfirmed) {
          this.hasPromptedGyro = true;
          this.delegate?.requestsGyroDisablePrompt();
        }
        break;
      }
      default:
        this.log(`← Unknown packet type ${msgType}`);
    }
  }

  /**
   * Run the oracle over every surviving candidate and adopt the first that passes.
   *
   * Read-only: it decrypts packets the cube sent anyway and never puts a candidate's key on
   * the wire. What DOES go out per candidate is the handshake — see `attemptHandshake`.
   */
  private runKeyDiscovery(rawBytes: Uint8Array): void {
    let sawPlausiblePacket = false;
    for (let index = 0; index < this.candidates.length; index++) {
      const candidate = this.candidates[index];
      const bytes = candidate.cipher.decrypt(rawBytes);
      if (!bytes) continue;
      const msgType = extractBits(bytes, 0, 8);
      const verdict = this.evaluateCandidate(candidate, msgType, bytes);
      if (verdict.kind === 'confirmed') {
        this.adoptCandidate(index, verdict.reason);
        return;
      }
      if (verdict.kind === 'plausible') sawPlausiblePacket = true;
    }
    if (!sawPlausiblePacket) this.noteUnconfirmedPacket();
  }

  /**
   * The key oracle: does inbound traffic PROVE this candidate's key, i.e. may it be written with?
   *
   * Three tests, any one settling it. The two payload tests fire on the handshake's own reply,
   * so a working cube's key is proven within a second of connecting; the move-pair rule is the
   * fallback for a cube that streams without answering.
   *
   * What none of them may be is a bare type check — a reply type is one byte, so noise claims
   * to be one every ~85 packets. An earlier version accepted exactly that and accumulated it
   * across a session, which made a false confirmation a matter of time rather than luck.
   */
  private evaluateCandidate(candidate: KeyCandidate, msgType: number, bytes: Uint8Array): Verdict {
    if (msgType === 161 && parseCubeInfo(bytes).name === this.expectedInfoName()) {
      // The cube states its own name, which the app already knows from the advertisement.
      // Eight matching ASCII bytes is ~2^-64 under noise.
      return { kind: 'confirmed', reason: 'the cube reported its own name in the handshake reply' };
    }
    if (msgType === 163 && isPlausibleFaceletState(bytes)) {
      // 48 three-bit facelets: every value a real face AND exactly eight of each. Noise clears
      // both bars about once in 10^10 packets.
      return { kind: 'confirmed', reason: 'the handshake reply decoded to a valid cube state' };
    }
    if (msgType === 161 || msgType === 163 || msgType === 164) {
      // Right shape, unproven contents.
      return { kind: 'plausible' };
    }
    if (msgType !== 165) {
      // 171 is gyro telemetry: plausible, proves nothing, far too common to count as noise.
      return msgType === 171 ? { kind: 'plausible' } : { kind: 'noise' };
    }

    const moveCnt = extractBits(bytes, 88, 8);
    const slots: number[] = [];
    for (let i = 0; i < 5; i++) slots.push(extractBits(bytes, 96 + i * 5, 5));
    if (slots[0] >= 12) return { kind: 'noise' };

    const previous = candidate.lastMovePacket;
    candidate.lastMovePacket = { moveCnt, slots };
    if (!previous) return { kind: 'plausible' };

    // At least two slots must line up, so `diff` is capped well below the buffer width — with
    // nothing left to compare, the check would pass on any two packets at all.
    const diff = (moveCnt - previous.moveCnt) & 0xff;
    if (diff < 1 || diff > 3) return { kind: 'plausible' };
    for (let i = 0; i < 5 - diff; i++) {
      if (slots[i + diff] !== previous.slots[i]) return { kind: 'plausible' };
    }
    return { kind: 'confirmed', reason: 'two consistent move packets' };
  }

  /** The cube reports 8 characters; the advertised name begins with the same ones. */
  private expectedInfoName(): string | null {
    if (!this.deviceName || this.deviceName.length < 8) return null;
    return this.deviceName.slice(0, 8);
  }

  private adoptCandidate(index: number, reason: string): void {
    const candidate = this.candidates[index];
    const changedKey = index !== 0;
    this.cipher = candidate.cipher;
    this.activeMAC = candidate.mac;
    this.keyConfirmed = true;
    this.candidates = [];

    this.log(`✓ AES key confirmed — MAC ${candidate.mac} (${reason}); writes enabled`);
    // Persisted per peripheral, so the next connection starts from a MAC that is KNOWN rather
    // than repeating the search.
    this.delegate?.didConfirmMAC(candidate.mac);

    if (!changedKey) return;

    // Everything decoded before this point came out of the wrong key: any moves reported were
    // noise that happened to pass the validity check, and `prevMoveCnt` is anchored to a
    // counter read out of that noise.
    this.log(
      '⚠️ MAC differs from the initial candidate — the moves turned during discovery were ' +
      'decoded with the wrong key, so move tracking and the cube state re-anchor here. ' +
      'Solve the cube (or press Reset Cube) if the two disagree.',
    );
    this.prevMoveCnt = -1;
    this.localHwBuffer = [-1, -1, -1, -1, -1];
    this.delegate?.requestsStateReset();
    this.didSendInitialRequests = false; // the first handshake was encrypted with the wrong key
    this.handshakeAttempts = 0;
    void this.sendInitialRequests();
  }

  private noteUnconfirmedPacket(): void {
    this.unconfirmedPacketCount += 1;
    if (this.didWarnUnconfirmed || this.unconfirmedPacketCount < UNCONFIRMED_WARNING_THRESHOLD) return;
    this.didWarnUnconfirmed = true;
    this.log(
      `⚠️ ${this.unconfirmedPacketCount} packets decoded to noise for '${this.deviceName ?? '?'}' ` +
      `under every candidate MAC (${this.candidates.map((c) => c.mac).join(', ')}) — this cube's ` +
      'MAC is none of them. Moves it reports will be nonsense, and nothing further will be sent to it.',
    );
    // The other dead end: the cube streams, but nothing decodes. The handshake rotation cannot
    // help — its retries stop as soon as any packet arrives — so it gets the same prompt.
    this.requestManualMAC();
  }

  private handleMovePacket(bytes: Uint8Array): void {
    const moveCnt = extractBits(bytes, 88, 8);

    const hwBuffer: number[] = new Array(5).fill(0);
    let invalidMove = false;
    for (let i = 0; i < 5; i++) {
      const m = extractBits(bytes, 96 + i * 5, 5);
      if (m >= 12) {
        invalidMove = true;
        hwBuffer[i] = 0;
      } else {
        hwBuffer[i] = m;
      }
    }

    // A packet whose buffer isn't fully valid is dropped BEFORE the baseline is read. Advancing
    // the baseline anyway silently turns "ignore this packet" into "forget the moves it
    // described": the next good packet computes its diff from the skipped counter and reports
    // only what happened since. Leaving the baseline put means those moves come back in the
    // next packet's diff, which is the entire purpose of the 5-slot rolling buffer.
    if (invalidMove) {
      this.log(
        `⚠️ Packet skipped — invalid slot(s) in hw buffer (moveCnt=${moveCnt}, baseline stays ${this.prevMoveCnt})`,
      );
      return;
    }

    if (this.prevMoveCnt === -1) {
      this.prevMoveCnt = moveCnt;
      this.localHwBuffer = hwBuffer;
      this.log(`Move: first packet, baseline moveCnt=${moveCnt}`);
      return;
    }
    if (moveCnt === this.prevMoveCnt) return;

    const moveDiff = (moveCnt - this.prevMoveCnt) & 0xff;

    if (moveDiff <= 5) {
      const mismatches: string[] = [];
      for (let i = 0; i < 5 - moveDiff; i++) {
        const hwVal = hwBuffer[i + moveDiff];
        const localVal = this.localHwBuffer[i];
        if (localVal >= 0 && hwVal !== localVal) {
          mismatches.push(`slot${i + moveDiff}: hw=${hwVal} local=${localVal}`);
        }
      }
      if (mismatches.length) this.log(`⚠️ Buffer mismatch — ${mismatches.join(', ')}`);
    } else {
      this.log(`⚠️ moveDiff=${moveDiff} > 5: cannot recover all missed moves`);
    }

    const movesToApply = Math.min(moveDiff, 5);
    const wcaIndices: number[] = [];
    for (let i = movesToApply - 1; i >= 0; i--) wcaIndices.push(hwBuffer[i]);
    if (wcaIndices.length) this.delegate?.didDecodeMoves(wcaIndices);

    this.localHwBuffer = hwBuffer;
    this.prevMoveCnt = moveCnt;
  }

  clear(): void {
    this.timers.clear();
    this.context = null;
    this.keyInitialized = false;
    this.keyConfirmed = false;
    this.candidates = [];
    this.cipher = null;
    this.activeMAC = '';
    // Not persistence — `CubeConnection` re-supplies both on the next connection.
    this.manualMAC = null;
    this.advertisedMAC = null;
    this.packetsReceived = 0;
    this.didSendInitialRequests = false;
    this.didRequestManualMAC = false;
    this.subscribed = false;
    this.handshakeAttempts = 0;
    this.handshakeAttemptLimit = HANDSHAKE_MAX_ATTEMPTS;
    this.unconfirmedPacketCount = 0;
    this.didWarnUnconfirmed = false;
    this.gyroEnabled = false;
    this.hasPromptedGyro = false;
    this.gyroUserControlled = false;
    this.gyroDisableRequestedAt = null;
    this.prevMoveCnt = -1;
    this.localHwBuffer = [-1, -1, -1, -1, -1];
  }
}

// MARK: - Reply payload parsing (ported from cstimer's parseData / parseFacelet)

/**
 * Type 161: 8 ASCII name bytes at bits 8-71, then hardware and software versions as byte
 * pairs. Non-printable bytes render as "." so a noise decode is legible in a log rather than
 * injecting control characters into it.
 */
export function parseCubeInfo(bytes: ArrayLike<number>): {
  name: string;
  hardwareVersion: string;
  softwareVersion: string;
} {
  let name = '';
  for (let i = 0; i < 8; i++) {
    const c = extractBits(bytes, 8 + i * 8, 8);
    name += c >= 0x20 && c <= 0x7e ? String.fromCharCode(c) : '.';
  }
  const field = (start: number) => extractBits(bytes, start, 8);
  return {
    name,
    hardwareVersion: `${field(72)}.${field(80)}`,
    softwareVersion: `${field(88)}.${field(96)}`,
  };
}

/** Type 163: 48 facelets at bits 8-151, three bits each, in cstimer's FBUDLR face order. */
export function faceletValues(bytes: ArrayLike<number>): number[] {
  const out: number[] = [];
  for (let i = 0; i < 48; i++) out.push(extractBits(bytes, 8 + i * 3, 3));
  return out;
}

/**
 * Whether a type-163 payload really is a cube state — the strongest key test in this protocol.
 * Every three-bit code must name a real face (6 of the 8 codes are valid) AND there must be
 * exactly eight of each. Random bytes clear both about once in 10^10, against roughly 1 in 85
 * for "the type byte says 163".
 */
export function isPlausibleFaceletState(bytes: ArrayLike<number>): boolean {
  const counts = new Array<number>(8).fill(0);
  for (const value of faceletValues(bytes)) {
    if (value >= 6) return false;
    counts[value] += 1;
  }
  return counts.slice(0, 6).every((c) => c === 8);
}

export const moyuDescriptor: CubeDriverDescriptor = {
  id: 'moyu-wcu',
  namePrefixes: ['WCU'],
  serviceUUIDs: [SERVICE_UUID],
  // 0x0000 is an UNBOUND cube; Chromium rejected that company id until v130, and cstimer
  // carries a whole workaround list for it. Declared here because Web Bluetooth hands over no
  // manufacturer data at all for undeclared ids, and that blob is the web build's only
  // measured MAC source.
  manufacturerCompanyIds: [0x0000],
  create: () => new MoyuCubeDriver(),
};

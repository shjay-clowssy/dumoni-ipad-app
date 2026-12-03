import type { DumoniPipNative } from './dumoniNative';

/** PC 서버 GET /status 응답 (PC 쪽 계약). */
export type PcStatus = {
  streaming: boolean;
  ipadMode: boolean;
  clipSeq: number;
  clipHasText: boolean;
  clipHasImage: boolean;
};

const POLL_INTERVAL_MS = 1500;
const FETCH_TIMEOUT_MS = 5000;

// ---------------------------------------------------------------------------
// base64 (Hermes에 btoa/atob가 없을 수 있어 순수 JS로 구현)
// ---------------------------------------------------------------------------

const B64_CHARS =
  'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
const B64_LOOKUP: Record<string, number> = {};
for (let i = 0; i < B64_CHARS.length; i++) B64_LOOKUP[B64_CHARS[i]] = i;

export function bytesToBase64(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length; i += 3) {
    const b0 = bytes[i];
    const b1 = i + 1 < bytes.length ? bytes[i + 1] : 0;
    const b2 = i + 2 < bytes.length ? bytes[i + 2] : 0;
    const triple = (b0 << 16) | (b1 << 8) | b2;
    out += B64_CHARS[(triple >> 18) & 63];
    out += B64_CHARS[(triple >> 12) & 63];
    out += i + 1 < bytes.length ? B64_CHARS[(triple >> 6) & 63] : '=';
    out += i + 2 < bytes.length ? B64_CHARS[triple & 63] : '=';
  }
  return out;
}

export function base64ToBytes(base64: string): Uint8Array<ArrayBuffer> {
  const clean = base64.replace(/[^A-Za-z0-9+/]/g, '');
  const out = new Uint8Array(Math.ceil((clean.length * 3) / 4));
  let buffer = 0;
  let bits = 0;
  let pos = 0;
  for (const ch of clean) {
    buffer = (buffer << 6) | B64_LOOKUP[ch];
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out[pos++] = (buffer >> bits) & 0xff;
    }
  }
  return out.subarray(0, pos) as Uint8Array<ArrayBuffer>;
}

// ---------------------------------------------------------------------------
// 동기화 엔진
// ---------------------------------------------------------------------------

async function fetchWithTimeout(
  url: string,
  init?: RequestInit,
): Promise<Response> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);
  try {
    return await fetch(url, { ...init, signal: controller.signal });
  } finally {
    clearTimeout(timer);
  }
}

/**
 * PC 서버와의 클립보드 동기화 (글·그림만).
 *
 * - /status를 주기적으로 폴링해 연결 상태와 clipSeq 변화를 본다.
 * - PC 쪽 변경(clipSeq 증가, 단 내 POST로 생긴 seq는 제외)을 가져와
 *   UIPasteboard에 쓴다.
 * - 아이패드 쪽 변경(UIPasteboard changeCount 변화)을 PC로 POST한다.
 *   내가 방금 쓴 변경은 changeCount를 갱신해 둬서 되울림(에코)이 없다.
 */
export class ClipboardSync {
  private base: string;
  private native: DumoniPipNative;
  private onStatus: (status: PcStatus | null) => void;
  private timer: ReturnType<typeof setInterval> | null = null;
  private ticking = false;
  /** 마지막으로 확인한 PC clipSeq. null이면 아직 기준점 없음. */
  private lastSeq: number | null = null;
  /** 내 POST가 만든 seq. 이 seq의 /status 변화는 에코로 취급한다. */
  private ownSeq: number | null = null;
  /** 마지막으로 확인한 UIPasteboard changeCount. */
  private lastChangeCount: number | null = null;

  constructor(
    baseAddress: string,
    native: DumoniPipNative,
    onStatus: (status: PcStatus | null) => void,
  ) {
    this.base = `http://${baseAddress}`;
    this.native = native;
    this.onStatus = onStatus;
  }

  start(): void {
    if (this.timer) return;
    void this.tick();
    this.timer = setInterval(() => void this.tick(), POLL_INTERVAL_MS);
  }

  stop(): void {
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = null;
    }
  }

  private async tick(): Promise<void> {
    if (this.ticking) return;
    this.ticking = true;
    try {
      await this.tickInner();
    } catch {
      // 개별 단계에서 이미 처리하므로 여기서는 삼킨다.
    } finally {
      this.ticking = false;
    }
  }

  private async tickInner(): Promise<void> {
    let status: PcStatus;
    try {
      const res = await fetchWithTimeout(`${this.base}/status`);
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      status = (await res.json()) as PcStatus;
    } catch {
      this.onStatus(null);
      return;
    }
    this.onStatus(status);

    // PC -> iPad
    if (this.lastSeq === null) {
      // 첫 폴링은 기준점만 잡는다 (연결 전 클립보드를 덮어쓰지 않기).
      this.lastSeq = status.clipSeq;
    } else if (status.clipSeq !== this.lastSeq) {
      if (status.clipSeq === this.ownSeq) {
        this.lastSeq = status.clipSeq;
      } else {
        const applied = await this.pullFromPc(status);
        if (applied) this.lastSeq = status.clipSeq;
        // 실패하면 lastSeq를 유지해 다음 틱에 다시 시도한다.
      }
    }

    // iPad -> PC
    await this.pushToPc();
  }

  private async pullFromPc(status: PcStatus): Promise<boolean> {
    try {
      if (status.clipHasImage) {
        const res = await fetchWithTimeout(`${this.base}/clip/image`);
        if (!res.ok) return false;
        const buf = new Uint8Array(await res.arrayBuffer());
        if (buf.length === 0) return false;
        this.native.setPasteboardImageBase64(bytesToBase64(buf));
      } else if (status.clipHasText) {
        const res = await fetchWithTimeout(`${this.base}/clip/text`);
        if (!res.ok) return false;
        const data = (await res.json()) as { seq: number; text: string };
        if (typeof data.text === 'string') {
          this.native.setPasteboardText(data.text);
        }
      }
      // 내가 쓴 것으로 changeCount가 바뀌므로 기준을 갱신해 에코를 막는다.
      this.lastChangeCount = this.native.getPasteboardInfo().changeCount;
      return true;
    } catch {
      return false;
    }
  }

  private async pushToPc(): Promise<void> {
    let info;
    try {
      info = this.native.getPasteboardInfo();
    } catch {
      return;
    }
    if (this.lastChangeCount === null) {
      this.lastChangeCount = info.changeCount;
      return;
    }
    if (info.changeCount === this.lastChangeCount) return;
    this.lastChangeCount = info.changeCount;

    try {
      if (info.hasImage) {
        const base64 = this.native.getPasteboardImageBase64();
        if (!base64) return;
        const res = await fetchWithTimeout(`${this.base}/clip/image`, {
          method: 'POST',
          headers: { 'Content-Type': 'image/png' },
          body: base64ToBytes(base64),
        });
        if (res.ok) {
          const data = (await res.json()) as { seq: number };
          this.ownSeq = data.seq;
          this.lastSeq = data.seq;
        }
      } else if (info.hasText) {
        const text = this.native.getPasteboardText();
        if (text == null) return;
        const res = await fetchWithTimeout(`${this.base}/clip/text`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ text }),
        });
        if (res.ok) {
          const data = (await res.json()) as { seq: number };
          this.ownSeq = data.seq;
          this.lastSeq = data.seq;
        }
      }
    } catch {
      // 이 변경은 건너뛴다. 다음 변경 때 다시 시도된다.
    }
  }
}

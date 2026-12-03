import type { DumoniPipNative } from './dumoniNative';

/** PC 서버 GET /clipboard 응답 (v2.5부터 있던 웹 클립보드 계약). */
export type PcClipState = {
  text: string;
  updated_at: number;
  source: string;
  image_version: number;
  image_updated_at: number;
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
 * PC 쪽 계약은 웹 클립보드 페이지가 예전부터 쓰던 것을 그대로 쓴다.
 * - GET  /clipboard -> {text, updated_at, source, image_version, image_updated_at}
 * - POST /clipboard {text}            (iPad -> PC 텍스트)
 * - GET  /image     -> PNG 바이트     (PC -> iPad 이미지)
 * - POST /image     {png_base64}      (iPad -> PC 이미지)
 *
 * 변경 감지는 서버가 주는 updated_at / image_version으로 하고, 에코 방지는
 * 두 겹이다: ① 서버 state의 source가 ipad 계열이면 내가 올린 것이므로
 * 내려받지 않는다. ② 내가 UIPasteboard에 쓴 직후의 changeCount를 기준값으로
 * 갱신해 두므로, 내 쓰기가 다시 업로드로 이어지지 않는다.
 */
export class ClipboardSync {
  private base: string;
  private native: DumoniPipNative;
  private onStatus: (online: boolean) => void;
  private timer: ReturnType<typeof setInterval> | null = null;
  private ticking = false;
  /** 마지막으로 확인한 PC 텍스트 updated_at. null이면 아직 기준점 없음. */
  private lastTextAt: number | null = null;
  /** 마지막으로 확인한 PC image_version. null이면 아직 기준점 없음. */
  private lastImageVersion: number | null = null;
  /** 내가 내려받거나 올린 마지막 텍스트 (내용 비교로 중복 적용 방지). */
  private lastKnownText: string | null = null;
  /** 내가 내려받거나 올린 마지막 이미지의 base64 (에코 비교용). */
  private lastKnownImageB64: string | null = null;
  /** 마지막으로 확인한 UIPasteboard changeCount. */
  private lastChangeCount: number | null = null;

  constructor(
    baseAddress: string,
    native: DumoniPipNative,
    onStatus: (online: boolean) => void,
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
    let state: PcClipState;
    try {
      const res = await fetchWithTimeout(`${this.base}/clipboard`);
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      state = (await res.json()) as PcClipState;
    } catch {
      this.onStatus(false);
      return;
    }
    this.onStatus(true);

    if (this.lastTextAt === null || this.lastImageVersion === null) {
      // 첫 폴링은 기준점만 잡는다 (연결 전에 복사해 둔 것을 덮어쓰지 않기).
      this.lastTextAt = state.updated_at;
      this.lastImageVersion = state.image_version;
      this.lastKnownText = state.text;
    } else {
      // PC -> iPad
      await this.pullFromPc(state);
    }

    // iPad -> PC
    await this.pushToPc();
  }

  private async pullFromPc(state: PcClipState): Promise<void> {
    const fromIpad =
      state.source === 'ipad' || state.source === 'ipad-image';

    // 이미지 변경이 우선 (기존 엔진과 같은 우선순위).
    if (state.image_version !== this.lastImageVersion) {
      this.lastImageVersion = state.image_version;
      if (!fromIpad) {
        try {
          const res = await fetchWithTimeout(`${this.base}/image`);
          if (res.ok) {
            const buf = new Uint8Array(await res.arrayBuffer());
            if (buf.length > 0) {
              const b64 = bytesToBase64(buf);
              this.native.setPasteboardImageBase64(b64);
              this.lastKnownImageB64 = b64;
              // 내가 쓴 것으로 changeCount가 바뀌므로 기준을 갱신해 에코를 막는다.
              this.lastChangeCount =
                this.native.getPasteboardInfo().changeCount;
            }
          }
        } catch {
          // 다음 변경 때 다시 시도된다.
        }
      }
      return;
    }

    if (state.updated_at !== this.lastTextAt) {
      this.lastTextAt = state.updated_at;
      if (fromIpad) return;
      if (typeof state.text === 'string' && state.text.length > 0) {
        if (state.text !== this.lastKnownText) {
          this.native.setPasteboardText(state.text);
          this.lastKnownText = state.text;
          this.lastChangeCount = this.native.getPasteboardInfo().changeCount;
        }
      }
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
        if (!base64 || base64 === this.lastKnownImageB64) return;
        const res = await fetchWithTimeout(`${this.base}/image`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ png_base64: base64 }),
        });
        if (res.ok) this.lastKnownImageB64 = base64;
      } else if (info.hasText) {
        const text = this.native.getPasteboardText();
        if (text == null || text === this.lastKnownText) return;
        const res = await fetchWithTimeout(`${this.base}/clipboard`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ text }),
        });
        if (res.ok) this.lastKnownText = text;
      }
    } catch {
      // 이 변경은 건너뛴다. 다음 변경 때 다시 시도된다.
    }
  }
}

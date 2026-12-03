import { NativeModule, requireNativeModule } from 'expo';

import type { DumoniPipModuleEvents, PasteboardInfo } from './DumoniPip.types';

declare class DumoniPipModule extends NativeModule<DumoniPipModuleEvents> {
  /** 이 기기에서 PiP를 쓸 수 있는지. */
  isPiPSupported(): boolean;
  /**
   * 상태 문구를 표시하는 PiP 창을 시작한다.
   * 실제로 시작되면 resolve(true), 시작 절차가 다른 요청으로 대체되면 resolve(false),
   * 실패하면 reject 된다. 시작 완료는 onPiPStart 이벤트로도 온다.
   */
  startPiP(status: string): Promise<boolean>;
  /** PiP를 종료한다. 종료 완료는 onPiPStop 이벤트로 온다. */
  stopPiP(): void;
  /** PiP 창에 표시할 상태 문구를 교체한다 (줄바꿈으로 여러 줄 가능). */
  updateStatus(status: string): void;

  /** UIPasteboard의 현재 상태 (변경 감지용). */
  getPasteboardInfo(): PasteboardInfo;
  getPasteboardText(): string | null;
  setPasteboardText(text: string): void;
  /** 붙여넣기 이미지를 PNG base64로 받는다. 없으면 null. */
  getPasteboardImageBase64(): string | null;
  setPasteboardImageBase64(base64: string): void;
}

export default requireNativeModule<DumoniPipModule>('DumoniPip');

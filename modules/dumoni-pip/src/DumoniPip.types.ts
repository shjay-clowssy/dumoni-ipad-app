// DumoniPip 네이티브 모듈의 타입 정의.

export type PasteboardInfo = {
  changeCount: number;
  hasText: boolean;
  hasImage: boolean;
};

export type DumoniPipModuleEvents = {
  /** PiP가 시작됐다. */
  onPiPStart: () => void;
  /** PiP가 종료됐다 (사용자가 닫았거나, 복귀가 끝난 뒤에도 온다). */
  onPiPStop: () => void;
  /** 사용자가 PiP 창의 복귀 버튼을 눌러 앱으로 돌아오려 한다. */
  onPiPRestore: () => void;
  /** PiP 시작에 실패했다. */
  onPiPError: (params: { message: string }) => void;
};

import type DumoniPipInstance from './modules/dumoni-pip/src/DumoniPipModule';

export type DumoniPipNative = typeof DumoniPipInstance;

// 네이티브 모듈(DumoniPip)이 포함되지 않은 구 빌드에서는 require가 실패한다.
// 그 경우 null을 돌려줘서, 앱이 PiP/클립보드 동기화 없이 스트리밍만으로
// 동작할 수 있게 한다 (기능 축소이지 크래시가 아니다).
let nativeModule: DumoniPipNative | null = null;
try {
  // 정적 import로 하면 모듈이 없는 빌드에서 앱 자체가 죽으므로 require로 감싼다.
  // eslint-disable-next-line @typescript-eslint/no-require-imports
  nativeModule = require('./modules/dumoni-pip/src/DumoniPipModule')
    .default as DumoniPipNative;
} catch {
  nativeModule = null;
}

export const DumoniPip: DumoniPipNative | null = nativeModule;

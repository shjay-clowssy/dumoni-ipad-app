import AsyncStorage from '@react-native-async-storage/async-storage';
import { useKeepAwake } from 'expo-keep-awake';
import { StatusBar } from 'expo-status-bar';
import { useCallback, useEffect, useRef, useState } from 'react';
import {
  ActivityIndicator,
  Animated,
  Image,
  Pressable,
  StyleSheet,
  Text,
  TextInput,
  View,
} from 'react-native';
import {
  RTCPeerConnection,
  RTCSessionDescription,
  RTCView,
} from 'react-native-webrtc';

import { ClipboardSync, type PcStatus } from './clipboardSync';
import { DumoniPip } from './dumoniNative';

const STORAGE_KEY = 'dumoni.pcAddress';
const DEFAULT_ADDRESS = 'DESKTOP-ONUDBU4.local:8765';
const ICE_GATHER_TIMEOUT_MS = 5000;
// 이름 주소(.local)의 mDNS 해석이 느린 경우를 감안해 넉넉히 잡는다.
const SIGNAL_TIMEOUT_MS = 30000;
// 커서 오버레이: PC가 DataChannel('cursor')로 보내는 정규화 좌표를 앱이 직접 그린다.
const CURSOR_HIDE_DELAY_MS = 1500;
const CURSOR_WIDTH = 30;
const CURSOR_HEIGHT = 45;
// 에셋(128x192) 실측 끝점 (9.5, 4)px을 표시 크기(30x45) 기준으로 환산한 값
const CURSOR_HOTSPOT = { x: 2.2, y: 0.9 };
// 영상 종횡비를 커서 메시지와 트랙 어디에서도 얻지 못할 때의 최종 폴백
// (PC 가상 디스플레이 2048x1536 기준. 실제 송출 해상도와 다르면 가장자리로
// 갈수록 오버레이가 어긋나므로 어디까지나 최후의 수단이다)
const FALLBACK_VIDEO_ASPECT = 4 / 3;

type Phase = 'idle' | 'connecting' | 'connected' | 'failed';

type Mode = 'form' | 'streaming' | 'pip';

/** 커서 채널의 최신 표본. 수신 시에는 여기까지만 기록하고, 실제 반영은 rAF 루프가 한다. */
type CursorSample = {
  x: number;
  y: number;
  visible: boolean;
  receivedAt: number;
};

/** PiP 상태창과 PiP 화면에 표시할 두 줄 상태 문구를 만든다 (PC 계약 규칙). */
function composeStatusText(addr: string, status: PcStatus | null): string {
  if (!status) return 'PC 연결 끊김\n다시 연결을 기다리는 중…';
  const cursor = status.ipadMode
    ? '아이패드'
    : status.streaming
      ? 'PC(확장 화면)'
      : 'PC';
  return `연결됨 · ${addr}\n커서: ${cursor}`;
}

/** 사용자가 입력한 주소를 "호스트:포트" 형태로 정규화한다. */
function normalizeAddress(raw: string): string {
  let addr = raw.trim();
  addr = addr.replace(/^https?:\/\//i, '');
  const slash = addr.indexOf('/');
  if (slash >= 0) addr = addr.slice(0, slash);
  if (addr && !addr.includes(':')) addr = `${addr}:8765`;
  return addr;
}

/** non-trickle 방식: ICE 호스트 후보 수집이 끝날 때까지 기다린다. */
function waitForIceGatheringComplete(pc: RTCPeerConnection): Promise<void> {
  if (pc.iceGatheringState === 'complete') return Promise.resolve();
  return new Promise((resolve) => {
    const started = Date.now();
    const timer = setInterval(() => {
      if (
        pc.iceGatheringState === 'complete' ||
        Date.now() - started > ICE_GATHER_TIMEOUT_MS
      ) {
        clearInterval(timer);
        resolve();
      }
    }, 100);
  });
}

export default function App() {
  useKeepAwake();

  const [address, setAddress] = useState(DEFAULT_ADDRESS);
  const [phase, setPhase] = useState<Phase>('idle');
  const [statusText, setStatusText] = useState('');
  const [errorText, setErrorText] = useState<string | null>(null);
  const [streamUrl, setStreamUrl] = useState<string | null>(null);
  const pcRef = useRef<RTCPeerConnection | null>(null);

  // 세션(스트리밍/PiP를 관통하는 연결 단위)과 PiP 상태.
  // 세션이 살아 있는 동안 클립보드 동기화가 돌고, 스트림은 그 위에서
  // 붙었다 떨어졌다 한다.
  const [mode, setMode] = useState<Mode>('form');
  const [pipSupported] = useState<boolean>(() => {
    try {
      return DumoniPip?.isPiPSupported() ?? false;
    } catch {
      return false;
    }
  });
  // v8.1: 버튼이 안 보이면 원인을 알 수 없어서, 미지원 사유를 따로 잡아 둔다.
  // DumoniPip이 null이면 네이티브 모듈이 빌드에 안 들어간 것이고,
  // isPiPSupported()가 false면 이 기기에서 PiP를 쓸 수 없는 것이다.
  const [pipUnsupportedReason] = useState<string>(() => {
    if (!DumoniPip) return '네이티브 모듈(DumoniPip)이 이 빌드에 없음';
    try {
      return DumoniPip.isPiPSupported() ? '' : '이 기기에서 PiP 미지원';
    } catch {
      return 'PiP 지원 확인 중 오류';
    }
  });
  const [pipStatusText, setPipStatusText] = useState('');
  const [viewerNotice, setViewerNotice] = useState<string | null>(null);
  const syncRef = useRef<ClipboardSync | null>(null);
  const sessionAddrRef = useRef<string | null>(null);
  const pipActiveRef = useRef(false);
  const restoringRef = useRef(false);
  const pipIntentionalStopRef = useRef(false);
  const lastPipTextRef = useRef('');

  // 커서 오버레이 상태: 위치는 Animated 값으로만 갱신해 리렌더를 피하고,
  // 표시 여부만 state로 관리한다.
  const [cursorVisible, setCursorVisibleState] = useState(false);
  const cursorVisibleRef = useRef(false);
  const [cursorTranslate] = useState(() => new Animated.ValueXY({ x: 0, y: 0 }));
  // v8.2: 수신 경로는 최신 표본만 ref에 남기고, 실제 반영은 rAF 루프가
  // 프레임마다 최신 표본 하나로만 수행한다. 메시지마다 setValue·setState·
  // 타이머 재설정을 하면 초당 최대 60회의 갱신이 JS 스레드에 쌓이고,
  // 몰려 도착한 오래된 위치까지 전부 그리게 돼 체감 지연이 커진다.
  const cursorSampleRef = useRef<CursorSample | null>(null);
  const cursorAppliedAtRef = useRef(0);
  const viewerSizeRef = useRef({ width: 0, height: 0 });
  const videoAspectRef = useRef(FALLBACK_VIDEO_ASPECT);
  // 커서 메시지의 실제 프레임 크기(w,h)가 한 번이라도 오면 그 종횡비를
  // 최우선으로 고정한다 (트랙 getSettings가 나중에 덮지 못하게).
  const frameSizeLockedRef = useRef(false);

  const setCursorVisible = useCallback((visible: boolean) => {
    if (cursorVisibleRef.current === visible) return;
    cursorVisibleRef.current = visible;
    setCursorVisibleState(visible);
  }, []);

  const hideCursor = useCallback(() => {
    // 표본을 비워 rAF 루프가 커서를 다시 표시하지 않게 한다.
    cursorSampleRef.current = null;
    setCursorVisible(false);
  }, [setCursorVisible]);

  /** 정규화 좌표(0..1)를 contain 표시 영역 기준 픽셀 좌표로 변환한다. */
  const mapCursorPoint = useCallback((nx: number, ny: number) => {
    const { width: cw, height: ch } = viewerSizeRef.current;
    if (cw <= 0 || ch <= 0) return null;
    const aspect = videoAspectRef.current;
    let vw = cw;
    let vh = cw / aspect;
    if (vh > ch) {
      vh = ch;
      vw = ch * aspect;
    }
    const ox = (cw - vw) / 2;
    const oy = (ch - vh) / 2;
    return {
      x: ox + nx * vw - CURSOR_HOTSPOT.x,
      y: oy + ny * vh - CURSOR_HOTSPOT.y,
    };
  }, []);

  /** DataChannel('cursor') 메시지 처리: {"x":0..1,"y":0..1,"v":1|0,"w":프레임너비,"h":프레임높이} */
  const handleCursorData = useCallback(
    (raw: unknown) => {
      if (typeof raw !== 'string') return;
      let msg: any;
      try {
        msg = JSON.parse(raw);
      } catch {
        return;
      }
      const { x, y, v, w, h } = msg ?? {};
      if (typeof x !== 'number' || typeof y !== 'number') return;

      // PC가 함께 보낸 실제 프레임 크기가 있으면, 이 메시지의 좌표 변환부터
      // 그 종횡비로 계산한다 (contain 표시 영역이 실제 영상과 일치하게).
      if (typeof w === 'number' && typeof h === 'number' && w > 0 && h > 0) {
        videoAspectRef.current = w / h;
        frameSizeLockedRef.current = true;
      }

      // v8.2: 수신 시점에는 파싱·종횡비 확정과 최신 표본 기록까지만 한다.
      // 위치 적용·표시 전환·숨김 판정은 rAF 루프가 프레임마다 이 표본
      // 하나로 수행하므로, 메시지가 몰려 도착해도 오래된 위치를 차례로
      // 그리는 일이 없다. v=0은 가시성 false 표본으로 기록돼 다음
      // 프레임에 숨겨진다.
      cursorSampleRef.current = {
        x,
        y,
        visible: v !== 0,
        receivedAt: Date.now(),
      };
    },
    [],
  );

  // v8.2: 커서 반영 루프. 프레임마다 최신 표본만 적용한다.
  // - 새 표본이 있으면 그 위치만 setValue한다 (중간 위치는 버려진다)
  // - 표시 여부는 setCursorVisible 내부 가드로 실제 변경 시에만 setState
  // - 마지막 수신 후 CURSOR_HIDE_DELAY_MS가 지나면 숨긴다
  useEffect(() => {
    let rafId = 0;
    const tick = () => {
      rafId = requestAnimationFrame(tick);
      const sample = cursorSampleRef.current;
      if (!sample) return;
      if (
        !sample.visible ||
        Date.now() - sample.receivedAt > CURSOR_HIDE_DELAY_MS
      ) {
        setCursorVisible(false);
        return;
      }
      if (cursorAppliedAtRef.current !== sample.receivedAt) {
        cursorAppliedAtRef.current = sample.receivedAt;
        const pt = mapCursorPoint(sample.x, sample.y);
        if (pt) cursorTranslate.setValue(pt);
      }
      setCursorVisible(true);
    };
    rafId = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(rafId);
  }, [cursorTranslate, mapCursorPoint, setCursorVisible]);

  // 저장된 PC 주소 불러오기
  useEffect(() => {
    AsyncStorage.getItem(STORAGE_KEY)
      .then((saved) => {
        if (saved) setAddress(saved);
      })
      .catch(() => {});
  }, []);

  const closePc = useCallback(() => {
    hideCursor();
    if (pcRef.current) {
      try {
        pcRef.current.close();
      } catch {
        // 이미 닫힌 경우 무시
      }
      pcRef.current = null;
    }
  }, [hideCursor]);

  const stopSession = useCallback(() => {
    syncRef.current?.stop();
    syncRef.current = null;
    sessionAddrRef.current = null;
  }, []);

  const startSession = useCallback((addr: string) => {
    sessionAddrRef.current = addr;
    // 네이티브 모듈이 없는 구 빌드에서는 동기화 없이 스트리밍만 한다.
    const native = DumoniPip;
    if (!native || syncRef.current) return;
    const sync = new ClipboardSync(addr, native, (status) => {
      const text = composeStatusText(addr, status);
      if (text !== lastPipTextRef.current) {
        lastPipTextRef.current = text;
        setPipStatusText(text);
        if (pipActiveRef.current) {
          native.updateStatus(text);
        }
      }
    });
    syncRef.current = sync;
    sync.start();
  }, []);

  /** 의도적인 PiP 종료(복귀/연결 끊기). onPiPStop이 세션을 끝내지 않게 표시한다. */
  const stopPiPIntentionally = useCallback(() => {
    if (!pipActiveRef.current) return;
    pipIntentionalStopRef.current = true;
    pipActiveRef.current = false;
    DumoniPip?.stopPiP();
  }, []);

  useEffect(
    () => () => {
      closePc();
      stopSession();
    },
    [closePc, stopSession],
  );

  const fail = useCallback(
    (message: string) => {
      closePc();
      stopSession();
      stopPiPIntentionally();
      setStreamUrl(null);
      setErrorText(message);
      setPhase('failed');
      setMode('form');
    },
    [closePc, stopPiPIntentionally, stopSession],
  );

  const disconnect = useCallback(() => {
    closePc();
    stopSession();
    stopPiPIntentionally();
    setStreamUrl(null);
    setErrorText(null);
    setStatusText('');
    setPhase('idle');
    setMode('form');
  }, [closePc, stopPiPIntentionally, stopSession]);

  const connect = useCallback(async () => {
    const addr = normalizeAddress(address);
    if (!addr) {
      setErrorText('PC 주소를 입력해 주세요.');
      setPhase('failed');
      return;
    }
    setAddress(addr);
    setErrorText(null);
    setViewerNotice(null);
    setStreamUrl(null);
    setPhase('connecting');
    setStatusText('연결 준비 중…');
    AsyncStorage.setItem(STORAGE_KEY, addr).catch(() => {});

    closePc();
    // 새 연결에서는 종횡비를 초기화한다 (이전 세션의 프레임 크기가 남지 않게).
    videoAspectRef.current = FALLBACK_VIDEO_ASPECT;
    frameSizeLockedRef.current = false;
    // STUN 없이 같은 LAN의 호스트 후보만으로 연결한다 (PC 서버와 동일 방식).
    const pc = new RTCPeerConnection({ iceServers: [] });
    pcRef.current = pc;

    pc.addEventListener('track', (event: any) => {
      const stream = event?.streams?.[0];
      if (stream) {
        setStreamUrl(stream.toURL());
      }
      // 영상 종횡비의 보조 출처: 원격 트랙의 getSettings()는
      // react-native-webrtc(iOS)에서 너비/높이를 주지 않는 경우가 많아
      // (원격 트랙 settings가 비어 있음) 실제로는 커서 메시지의 w,h가
      // 주 경로이고, 이쪽은 프레임 크기가 고정되기 전까지만 반영한다.
      try {
        const s = event?.track?.getSettings?.();
        if (!frameSizeLockedRef.current && s && s.width > 0 && s.height > 0) {
          videoAspectRef.current = s.width / s.height;
        }
      } catch {
        // 설정을 못 얻으면 기존 종횡비를 그대로 쓴다
      }
    });
    pc.addEventListener('connectionstatechange', () => {
      if (pc.connectionState === 'connected') {
        setPhase('connected');
        setStatusText('');
        setMode('streaming');
        // 세션 시작: 클립보드 동기화 폴링이 여기서부터 돈다.
        // PiP에서 복귀한 재연결이면 startSession이 중복 실행을 막는다.
        startSession(addr);
      } else if (pc.connectionState === 'failed') {
        fail(
          'WebRTC 연결이 실패했습니다. iPad와 PC가 같은 네트워크에 있는지, 방화벽이 막고 있지 않은지 확인해 주세요.',
        );
      }
    });

    try {
      pc.addTransceiver('video', { direction: 'recvonly' });

      // 커서 위치 채널은 offer에 포함돼 협상되도록 createOffer 전에 만든다.
      const cursorChannel = pc.createDataChannel('cursor');
      cursorChannel.addEventListener('message', (event: any) => {
        handleCursorData(event?.data);
      });

      const offer = await pc.createOffer();
      await pc.setLocalDescription(offer);

      setStatusText('ICE 후보 수집 중…');
      await waitForIceGatheringComplete(pc);

      const sdp = pc.localDescription?.sdp;
      if (!sdp) throw new Error('offer SDP를 만들지 못했습니다.');

      // 이름 주소(.local)는 mDNS 해석이 느릴 수 있어, 요청이 취소·실패하면
      // 새 AbortController로 한 번 더 시도한다.
      let res: Response | null = null;
      let lastFetchError: unknown = null;
      for (let attempt = 0; attempt < 2; attempt++) {
        setStatusText(
          attempt === 0 ? 'PC에 연결 요청 중…' : 'PC에 연결 재시도 중…',
        );
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), SIGNAL_TIMEOUT_MS);
        try {
          res = await fetch(`http://${addr}/webrtc/offer`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ type: 'offer', sdp }),
            signal: controller.signal,
          });
          lastFetchError = null;
          break;
        } catch (fetchError) {
          lastFetchError = fetchError;
        } finally {
          clearTimeout(timer);
        }
      }
      if (!res) {
        throw lastFetchError ?? new Error('PC에 연결 요청을 보내지 못했습니다.');
      }
      if (!res.ok) {
        throw new Error(
          `PC가 연결을 거부했습니다 (HTTP ${res.status}). PC에서 Dumoni 앱이 실행 중인지 확인해 주세요.`,
        );
      }
      const answer = await res.json();
      await pc.setRemoteDescription(new RTCSessionDescription(answer));
      setStatusText('화면 수신 대기 중…');
    } catch (e: any) {
      if (pcRef.current !== pc) return; // 그 사이 연결이 해제된 경우
      let message: string;
      if (e?.name === 'AbortError') {
        message =
          'PC 응답 시간이 초과됐습니다. 주소가 맞는지, PC와 같은 네트워크인지 확인해 주세요.';
      } else {
        message =
          e instanceof Error
            ? e.message
            : '알 수 없는 오류로 연결에 실패했습니다.';
      }
      // 이름 주소(.local)는 해석이 느려 실패할 수 있으므로 숫자 IP 입력도 안내한다.
      const host = addr.split(':')[0];
      if (host.toLowerCase().endsWith('.local')) {
        message +=
          '\n이름 주소 해석이 느릴 수 있습니다. PC의 숫자 IP(예: 192.168.2.58:8765)를 직접 입력해 보세요.';
      }
      fail(message);
    }
  }, [address, closePc, fail, handleCursorData, startSession]);

  // 최신 connect를 네이티브 이벤트 리스너에서 참조하기 위한 ref.
  const connectRef = useRef<() => void>(() => {});
  useEffect(() => {
    connectRef.current = () => {
      void connect();
    };
  }, [connect]);

  /** PiP를 접고 확장 화면 스트림으로 복귀한다. */
  const resumeStreaming = useCallback(() => {
    stopPiPIntentionally();
    setMode('streaming');
    connectRef.current();
  }, [stopPiPIntentionally]);

  /** "상태창으로 전환" 버튼: 사용자 제스처에서 PiP를 시작한다. */
  const enterPiP = useCallback(async () => {
    if (!DumoniPip) return;
    setViewerNotice(null);
    const addr = sessionAddrRef.current ?? normalizeAddress(address);
    const initial =
      lastPipTextRef.current || `연결됨 · ${addr}\n커서: PC(확장 화면)`;
    try {
      const started = await DumoniPip.startPiP(initial);
      if (!started) {
        setViewerNotice('상태창을 시작하지 못했습니다. 다시 시도해 주세요.');
      }
      // 실제 전환(스트림 종료, PiP 모드 진입)은 onPiPStart 이벤트에서 처리한다.
    } catch {
      setViewerNotice('상태창 시작에 실패했습니다. 잠시 후 다시 시도해 주세요.');
    }
  }, [address]);

  // PiP 네이티브 이벤트 구독.
  useEffect(() => {
    if (!DumoniPip) return;
    const subStart = DumoniPip.addListener('onPiPStart', () => {
      pipActiveRef.current = true;
      // 스트림을 끊어 PC가 BLE 엣지(아이패드) 모드로 넘어가게 한다.
      // 세션(클립보드 동기화)은 유지된다.
      closePc();
      setStreamUrl(null);
      setStatusText('');
      setPhase('idle');
      setMode('pip');
    });
    const subRestore = DumoniPip.addListener('onPiPRestore', () => {
      restoringRef.current = true;
      setMode('streaming');
      connectRef.current();
    });
    const subStop = DumoniPip.addListener('onPiPStop', () => {
      pipActiveRef.current = false;
      if (restoringRef.current) {
        restoringRef.current = false;
        return;
      }
      if (pipIntentionalStopRef.current) {
        pipIntentionalStopRef.current = false;
        return;
      }
      // 사용자가 PiP 창의 닫기 버튼으로 직접 종료한 경우: 세션까지 끝낸다.
      stopSession();
      setMode('form');
      setPhase('idle');
      setStreamUrl(null);
    });
    const subError = DumoniPip.addListener('onPiPError', (params) => {
      setViewerNotice(`상태창 오류: ${params?.message ?? '알 수 없는 오류'}`);
    });
    return () => {
      subStart.remove();
      subRestore.remove();
      subStop.remove();
      subError.remove();
    };
  }, [closePc, stopSession]);

  const isViewing = streamUrl !== null;

  return (
    <View style={styles.root}>
      <StatusBar hidden />

      {mode === 'pip' ? (
        <View style={styles.formRoot}>
          <Text style={styles.title}>상태창 모드</Text>
          <Text style={styles.pipStatusText}>
            {pipStatusText || '상태 확인 중…'}
          </Text>
          <Text style={styles.note}>
            홈으로 나가거나 다른 앱으로 전환하면 작은 상태창이 떠 있고, 그
            동안 마우스·키보드 공유와 클립보드 동기화(글·그림)가
            유지됩니다. 상태창의 복귀 버튼을 누르면 확장 화면으로
            돌아옵니다.
          </Text>
          <Pressable style={styles.connectButton} onPress={resumeStreaming}>
            <Text style={styles.connectButtonText}>확장 화면으로 복귀</Text>
          </Pressable>
          <Pressable style={styles.pipDisconnectButton} onPress={disconnect}>
            <Text style={styles.disconnectButtonText}>연결 끊기</Text>
          </Pressable>
        </View>
      ) : isViewing ? (
        <View
          style={styles.viewerRoot}
          onLayout={(e) => {
            const { width, height } = e.nativeEvent.layout;
            viewerSizeRef.current = { width, height };
          }}
        >
          <RTCView
            streamURL={streamUrl}
            style={styles.video}
            objectFit="contain"
          />
          {cursorVisible ? (
            <Animated.View
              pointerEvents="none"
              style={[
                styles.cursorOverlay,
                {
                  transform: cursorTranslate.getTranslateTransform(),
                },
              ]}
            >
              <Image
                source={require('./assets/cursor-arrow.png')}
                style={styles.cursorImage}
                resizeMode="contain"
              />
            </Animated.View>
          ) : null}
          <View style={styles.statusChip}>
            <Text style={styles.statusChipText}>
              {phase === 'connected' ? '연결됨' : '연결 중…'} ·{' '}
              {normalizeAddress(address)}
            </Text>
          </View>
          <Pressable style={styles.disconnectButton} onPress={disconnect}>
            <Text style={styles.disconnectButtonText}>연결 끊기</Text>
          </Pressable>
          {pipSupported ? (
            <Pressable style={styles.pipButton} onPress={enterPiP}>
              <Text style={styles.disconnectButtonText}>상태창으로 전환</Text>
            </Pressable>
          ) : (
            // v8.1: 미지원이어도 버튼 자리를 남겨 원인을 화면에 보여준다.
            // 예전에는 조건이 false면 버튼이 통째로 사라져서, 빌드에 모듈이
            // 빠졌는지 기기가 미지원인지 구분할 방법이 없었다.
            <Pressable
              style={styles.pipButtonDisabled}
              onPress={() =>
                setViewerNotice(
                  `상태창 사용 불가: ${pipUnsupportedReason}. 저장소에 modules/dumoni-pip 폴더가 있는지, 설치한 .ipa가 최신 v8 빌드인지 확인해 주세요.`,
                )
              }
            >
              <Text style={styles.disconnectButtonText}>
                상태창으로 전환 (사용 불가)
              </Text>
            </Pressable>
          )}
          {viewerNotice ? (
            <View style={styles.noticeChip}>
              <Text style={styles.statusChipText}>{viewerNotice}</Text>
            </View>
          ) : null}
        </View>
      ) : (
        <View style={styles.formRoot}>
          <Text style={styles.title}>Dumoni 화면 수신</Text>
          <Text style={styles.subtitle}>
            Windows PC의 확장 화면을 WebRTC로 수신합니다.
          </Text>

          <Text style={styles.label}>PC 주소</Text>
          <TextInput
            style={styles.input}
            value={address}
            onChangeText={setAddress}
            placeholder={DEFAULT_ADDRESS}
            placeholderTextColor="#777"
            autoCapitalize="none"
            autoCorrect={false}
            keyboardType="url"
            editable={phase !== 'connecting'}
          />
          <Text style={styles.hint}>
            예: DESKTOP-ONUDBU4.local:8765 또는 192.168.2.58:8765 (포트를
            생략하면 8765가 붙습니다)
          </Text>

          {phase === 'connecting' ? (
            <View style={styles.connectingRow}>
              <ActivityIndicator color="#fff" />
              <Text style={styles.statusText}>{statusText}</Text>
              <Pressable style={styles.cancelButton} onPress={disconnect}>
                <Text style={styles.cancelButtonText}>취소</Text>
              </Pressable>
            </View>
          ) : (
            <Pressable style={styles.connectButton} onPress={connect}>
              <Text style={styles.connectButtonText}>
                {phase === 'failed' ? '다시 시도' : '연결'}
              </Text>
            </Pressable>
          )}

          {phase === 'failed' && errorText ? (
            <Text style={styles.errorText}>{errorText}</Text>
          ) : null}

          <Text style={styles.note}>
            PC에서 Dumoni 앱이 실행 중이어야 하고, iPad와 PC가 같은
            Wi-Fi/네트워크에 연결돼 있어야 합니다. 처음 연결할 때 뜨는
            &lsquo;로컬 네트워크&rsquo; 허용 팝업에서 허용을 눌러 주세요.
          </Text>
        </View>
      )}
    </View>
  );
}

const styles = StyleSheet.create({
  root: {
    flex: 1,
    backgroundColor: '#000',
  },
  viewerRoot: {
    flex: 1,
    backgroundColor: '#000',
  },
  video: {
    flex: 1,
    backgroundColor: '#000',
  },
  cursorOverlay: {
    position: 'absolute',
    top: 0,
    left: 0,
  },
  cursorImage: {
    width: CURSOR_WIDTH,
    height: CURSOR_HEIGHT,
  },
  statusChip: {
    position: 'absolute',
    top: 16,
    left: 16,
    backgroundColor: 'rgba(0,0,0,0.55)',
    borderRadius: 8,
    paddingHorizontal: 10,
    paddingVertical: 6,
  },
  statusChipText: {
    color: '#fff',
    fontSize: 13,
  },
  disconnectButton: {
    position: 'absolute',
    right: 16,
    bottom: 16,
    backgroundColor: 'rgba(40,40,40,0.75)',
    borderRadius: 8,
    paddingHorizontal: 14,
    paddingVertical: 10,
  },
  disconnectButtonText: {
    color: '#fff',
    fontSize: 14,
  },
  pipButton: {
    position: 'absolute',
    left: 16,
    bottom: 16,
    backgroundColor: 'rgba(40,40,40,0.75)',
    borderRadius: 8,
    paddingHorizontal: 14,
    paddingVertical: 10,
  },
  pipButtonDisabled: {
    position: 'absolute',
    left: 16,
    bottom: 16,
    backgroundColor: 'rgba(90,40,40,0.75)',
    borderRadius: 8,
    paddingHorizontal: 14,
    paddingVertical: 10,
  },
  noticeChip: {
    position: 'absolute',
    top: 16,
    right: 16,
    maxWidth: '55%',
    backgroundColor: 'rgba(120,40,30,0.8)',
    borderRadius: 8,
    paddingHorizontal: 10,
    paddingVertical: 6,
  },
  pipStatusText: {
    color: '#fff',
    fontSize: 19,
    fontWeight: '600',
    textAlign: 'center',
    lineHeight: 28,
    marginBottom: 10,
  },
  pipDisconnectButton: {
    marginTop: 14,
    backgroundColor: '#333',
    borderRadius: 10,
    paddingHorizontal: 30,
    paddingVertical: 12,
  },
  formRoot: {
    flex: 1,
    alignItems: 'center',
    justifyContent: 'center',
    paddingHorizontal: 40,
    backgroundColor: '#111',
  },
  title: {
    color: '#fff',
    fontSize: 28,
    fontWeight: '700',
    marginBottom: 8,
  },
  subtitle: {
    color: '#aaa',
    fontSize: 15,
    marginBottom: 36,
  },
  label: {
    color: '#ddd',
    fontSize: 14,
    alignSelf: 'stretch',
    maxWidth: 520,
    marginBottom: 6,
  },
  input: {
    alignSelf: 'stretch',
    maxWidth: 520,
    backgroundColor: '#222',
    color: '#fff',
    fontSize: 17,
    borderRadius: 10,
    borderWidth: 1,
    borderColor: '#444',
    paddingHorizontal: 14,
    paddingVertical: 12,
  },
  hint: {
    color: '#888',
    fontSize: 12.5,
    alignSelf: 'stretch',
    maxWidth: 520,
    marginTop: 6,
  },
  connectButton: {
    marginTop: 28,
    backgroundColor: '#0a84ff',
    borderRadius: 10,
    paddingHorizontal: 44,
    paddingVertical: 14,
  },
  connectButtonText: {
    color: '#fff',
    fontSize: 17,
    fontWeight: '600',
  },
  connectingRow: {
    marginTop: 28,
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
  },
  statusText: {
    color: '#ddd',
    fontSize: 15,
  },
  cancelButton: {
    backgroundColor: '#333',
    borderRadius: 8,
    paddingHorizontal: 14,
    paddingVertical: 9,
  },
  cancelButtonText: {
    color: '#fff',
    fontSize: 14,
  },
  errorText: {
    color: '#ff6b60',
    fontSize: 14.5,
    marginTop: 20,
    maxWidth: 520,
    textAlign: 'center',
    lineHeight: 21,
  },
  note: {
    color: '#777',
    fontSize: 12.5,
    marginTop: 36,
    maxWidth: 520,
    textAlign: 'center',
    lineHeight: 18,
  },
});

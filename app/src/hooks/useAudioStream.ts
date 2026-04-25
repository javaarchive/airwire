import {useState, useCallback, useEffect, useRef} from 'react';
import {
  NativeModules,
  NativeEventEmitter,
  Platform,
  PermissionsAndroid,
} from 'react-native';
import {PERMISSIONS, request, RESULTS} from 'react-native-permissions';

const {AudioCaptureModule, MediaProjectionModule, AudioStreamEventEmitter} =
  NativeModules;

const eventEmitter = new NativeEventEmitter(AudioStreamEventEmitter);

export type StreamStatus = 'idle' | 'requesting' | 'streaming' | 'error';

export interface StreamOptions {
  sampleRate?: number;
  channels?: number;
  frameSize?: number;
  packetPacing?: boolean;
  repeatPackets?: number;
  verboseLogging?: boolean;
  volume?: number;
  logScaling?: boolean;
  muteLocal?: boolean;
}

export interface LogEntry {
  timestamp: number;
  level: 'info' | 'warn' | 'error';
  message: string;
}

export function useAudioStream() {
  const [status, setStatus] = useState<StreamStatus>('idle');
  const [error, setError] = useState<string | null>(null);
  const [logs, setLogs] = useState<LogEntry[]>([]);
  const onVolumeChangeRef = useRef<((vol: number) => void) | null>(null);

  const addLog = useCallback((level: LogEntry['level'], message: string) => {
    setLogs(prev => [...prev, {timestamp: Date.now(), level, message}]);
  }, []);

  const clearLogs = useCallback(() => {
    setLogs([]);
  }, []);

  // Listen for native Kotlin log events
  useEffect(() => {
    const sub = eventEmitter.addListener(
      'AudioStreamLog',
      (event: {level: string; message: string; timestamp: number}) => {
        // Handle volume change events from MediaSession
        if (event.level === 'volume_change') {
          const vol = parseInt(event.message, 10);
          if (!isNaN(vol) && onVolumeChangeRef.current) {
            onVolumeChangeRef.current(vol);
          }
          return;
        }

        const level = (
          event.level === 'error'
            ? 'error'
            : event.level === 'warn'
              ? 'warn'
              : 'info'
        ) as LogEntry['level'];
        setLogs(prev => [
          ...prev,
          {timestamp: event.timestamp || Date.now(), level, message: event.message},
        ]);
      },
    );
    return () => sub.remove();
  }, []);

  const setOnVolumeChange = useCallback(
    (cb: ((vol: number) => void) | null) => {
      onVolumeChangeRef.current = cb;
    },
    [],
  );

  const start = useCallback(
    async (host: string, port: number, options?: StreamOptions) => {
      if (Platform.OS !== 'android') {
        setStatus('error');
        setError('Only Android is supported');
        addLog('error', 'Only Android is supported');
        return;
      }

      try {
        setStatus('requesting');
        setError(null);
        addLog('info', 'Requesting RECORD_AUDIO permission...');

        const audioResult = await request(PERMISSIONS.ANDROID.RECORD_AUDIO);
        addLog('info', `RECORD_AUDIO result: ${audioResult}`);
        if (audioResult !== RESULTS.GRANTED) {
          throw new Error(`RECORD_AUDIO permission denied (${audioResult})`);
        }

        if (Platform.Version >= 33) {
          addLog('info', 'Requesting POST_NOTIFICATIONS permission...');
          const notifResult = await PermissionsAndroid.request(
            'android.permission.POST_NOTIFICATIONS' as any,
          );
          addLog('info', `POST_NOTIFICATIONS result: ${notifResult}`);
        }

        addLog('info', 'Requesting media projection...');
        const projection =
          await MediaProjectionModule.requestMediaProjection();
        const {code, data} = projection;
        addLog('info', `Media projection granted (code=${code}, data length=${data?.length})`);

        const opts = {
          sampleRate: options?.sampleRate ?? 48000,
          channels: options?.channels ?? 2,
          frameSize: options?.frameSize ?? 480,
          packetPacing: options?.packetPacing ?? true,
          repeatPackets: options?.repeatPackets ?? 1,
          verboseLogging: options?.verboseLogging ?? false,
          volume: options?.volume ?? 100,
          logScaling: options?.logScaling ?? false,
          muteLocal: options?.muteLocal ?? false,
        };

        addLog(
          'info',
          `Calling startCapture -> ${host}:${port} (${opts.sampleRate}Hz, ${opts.channels}ch, frame=${opts.frameSize}, pacing=${opts.packetPacing}, repeat=${opts.repeatPackets})`,
        );

        AudioCaptureModule.startCapture(code, data, host, port, opts);

        setStatus('streaming');
        addLog('info', 'startCapture dispatched to native');
      } catch (e: unknown) {
        setStatus('error');
        const message = e instanceof Error ? e.message : String(e);
        setError(message);
        addLog('error', message);
      }
    },
    [addLog],
  );

  const stop = useCallback(() => {
    addLog('info', 'Stopping capture...');
    AudioCaptureModule.stopCapture();
    setStatus('idle');
    setError(null);
    addLog('info', 'Capture stopped');
  }, [addLog]);

  const updateVolume = useCallback(
    (volume: number, logScaling: boolean) => {
      AudioCaptureModule.updateVolume(volume, logScaling);
    },
    [],
  );

  return {status, error, logs, start, stop, clearLogs, setOnVolumeChange, updateVolume};
}

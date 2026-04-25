import {useState, useCallback} from 'react';
import {NativeModules, Platform, PermissionsAndroid} from 'react-native';
import {PERMISSIONS, request, RESULTS} from 'react-native-permissions';

const {AudioCaptureModule, MediaProjectionModule} = NativeModules;

export type StreamStatus = 'idle' | 'requesting' | 'streaming' | 'error';

export interface StreamOptions {
  sampleRate?: number;
  channels?: number;
  frameSize?: number;
  packetPacing?: boolean;
  repeatPackets?: number;
}

export function useAudioStream() {
  const [status, setStatus] = useState<StreamStatus>('idle');
  const [error, setError] = useState<string | null>(null);

  const start = useCallback(
    async (host: string, port: number, options?: StreamOptions) => {
      if (Platform.OS !== 'android') {
        setStatus('error');
        setError('Only Android is supported');
        return;
      }

      try {
        setStatus('requesting');
        setError(null);

        const audioResult = await request(PERMISSIONS.ANDROID.RECORD_AUDIO);
        if (audioResult !== RESULTS.GRANTED) {
          throw new Error('RECORD_AUDIO permission denied');
        }

        // POST_NOTIFICATIONS requires API 33+, use PermissionsAndroid directly
        if (Platform.Version >= 33) {
          await PermissionsAndroid.request(
            'android.permission.POST_NOTIFICATIONS' as any,
          );
        }

        const projection = await MediaProjectionModule.requestMediaProjection();
        const {code, data} = projection;

        AudioCaptureModule.startCapture(code, data, host, port, {
          sampleRate: options?.sampleRate ?? 48000,
          channels: options?.channels ?? 2,
          frameSize: options?.frameSize ?? 480,
          packetPacing: options?.packetPacing ?? true,
          repeatPackets: options?.repeatPackets ?? 1,
        });

        setStatus('streaming');
      } catch (e: unknown) {
        setStatus('error');
        const message =
          e instanceof Error ? e.message : 'Unknown error';
        setError(message);
      }
    },
    [],
  );

  const stop = useCallback(() => {
    AudioCaptureModule.stopCapture();
    setStatus('idle');
    setError(null);
  }, []);

  return {status, error, start, stop};
}

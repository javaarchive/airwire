import React, {useState, useRef, useEffect, useCallback} from 'react';
import {
  SafeAreaView,
  ScrollView,
  StatusBar,
  StyleSheet,
  Text,
  TextInput,
  TouchableOpacity,
  View,
  Clipboard,
} from 'react-native';
import AsyncStorage from '@react-native-async-storage/async-storage';
import Slider from '@react-native-community/slider';
import {useAudioStream, StreamOptions} from './hooks/useAudioStream';

const CONFIG_KEY = '@airwire_config';

interface SavedConfig {
  host: string;
  port: string;
  sampleRate: string;
  channels: string;
  frameSize: string;
  packetPacing: boolean;
  repeatPackets: string;
}

function App(): React.JSX.Element {
  const [host, setHost] = useState('192.168.1.x');
  const [port, setPort] = useState('5005');
  const [sampleRate, setSampleRate] = useState('48000');
  const [channels, setChannels] = useState('2');
  const [frameSize, setFrameSize] = useState('480');
  const [packetPacing, setPacketPacing] = useState(true);
  const [repeatPackets, setRepeatPackets] = useState('1');
  const [verboseLogging, setVerboseLogging] = useState(false);
  const [volume, setVolume] = useState(100);
  const [logScaling, setLogScaling] = useState(false);
  const [muteLocal, setMuteLocal] = useState(false);

  const {status, error, logs, start, stop, clearLogs, setOnVolumeChange, updateVolume} = useAudioStream();

  // Sync volume slider when MediaSession changes volume via hardware keys
  useEffect(() => {
    setOnVolumeChange((vol: number) => setVolume(vol));
    return () => setOnVolumeChange(null);
  }, [setOnVolumeChange]);

  // Push volume changes to the native service in real-time during streaming
  const handleVolumeChange = useCallback(
    (val: number) => {
      setVolume(val);
      if (status === 'streaming') {
        updateVolume(val, logScaling);
      }
    },
    [status, logScaling, updateVolume],
  );

  // Also push when logScaling toggles during streaming
  useEffect(() => {
    if (status === 'streaming') {
      updateVolume(volume, logScaling);
    }
  }, [logScaling]); // eslint-disable-line react-hooks/exhaustive-deps
  const logScrollRef = useRef<ScrollView>(null);
  const configLoaded = useRef(false);

  useEffect(() => {
    AsyncStorage.getItem(CONFIG_KEY).then(raw => {
      if (raw) {
        try {
          const saved: SavedConfig = JSON.parse(raw);
          setHost(saved.host);
          setPort(saved.port);
          setSampleRate(saved.sampleRate);
          setChannels(saved.channels);
          setFrameSize(saved.frameSize);
          setPacketPacing(saved.packetPacing);
          setRepeatPackets(saved.repeatPackets);
        } catch {}
      }
      configLoaded.current = true;
    });
  }, []);

  const saveConfig = useCallback(() => {
    if (!configLoaded.current) return;
    const config: SavedConfig = {
      host,
      port,
      sampleRate,
      channels,
      frameSize,
      packetPacing,
      repeatPackets,
    };
    AsyncStorage.setItem(CONFIG_KEY, JSON.stringify(config)).catch(() => {});
  }, [host, port, sampleRate, channels, frameSize, packetPacing, repeatPackets]);

  useEffect(() => {
    saveConfig();
  }, [saveConfig]);

  useEffect(() => {
    logScrollRef.current?.scrollToEnd({animated: true});
  }, [logs]);

  const handleToggle = () => {
    if (status === 'streaming') {
      stop();
    } else {
      const options: StreamOptions = {
        sampleRate: parseInt(sampleRate, 10) || 48000,
        channels: parseInt(channels, 10) || 2,
        frameSize: parseInt(frameSize, 10) || 480,
        packetPacing,
        repeatPackets: parseInt(repeatPackets, 10) || 1,
        verboseLogging,
        volume,
        logScaling,
        muteLocal,
      };
      start(host, parseInt(port, 10) || 5005, options);
    }
  };

  const isActive = status === 'streaming' || status === 'requesting';

  const formatTime = (ts: number) => {
    const d = new Date(ts);
    return `${d.getHours().toString().padStart(2, '0')}:${d.getMinutes().toString().padStart(2, '0')}:${d.getSeconds().toString().padStart(2, '0')}.${d.getMilliseconds().toString().padStart(3, '0')}`;
  };

  return (
    <SafeAreaView style={styles.container}>
      <StatusBar barStyle="light-content" backgroundColor="#1a1a2e" />
      <ScrollView
        contentContainerStyle={styles.scrollContent}
        keyboardShouldPersistTaps="handled">
        <Text style={styles.title}>Airwire Streamer</Text>
        <Text style={styles.subtitle}>System Audio over UDP</Text>

        <View style={styles.card}>
          <Text style={styles.sectionTitle}>Connection</Text>

          <Text style={styles.label}>Host</Text>
          <TextInput
            style={styles.input}
            value={host}
            onChangeText={setHost}
            placeholder="192.168.1.x"
            placeholderTextColor="#666"
            editable={!isActive}
            autoCapitalize="none"
            autoCorrect={false}
          />

          <Text style={styles.label}>Port</Text>
          <TextInput
            style={styles.input}
            value={port}
            onChangeText={setPort}
            placeholder="5005"
            placeholderTextColor="#666"
            keyboardType="numeric"
            editable={!isActive}
          />
        </View>

        <View style={styles.card}>
          <Text style={styles.sectionTitle}>Audio Settings</Text>

          <Text style={styles.label}>Sample Rate (Hz)</Text>
          <TextInput
            style={styles.input}
            value={sampleRate}
            onChangeText={setSampleRate}
            placeholder="48000"
            placeholderTextColor="#666"
            keyboardType="numeric"
            editable={!isActive}
          />

          <Text style={styles.label}>Channels</Text>
          <TextInput
            style={styles.input}
            value={channels}
            onChangeText={setChannels}
            placeholder="2"
            placeholderTextColor="#666"
            keyboardType="numeric"
            editable={!isActive}
          />

          <Text style={styles.label}>Frame Size</Text>
          <TextInput
            style={styles.input}
            value={frameSize}
            onChangeText={setFrameSize}
            placeholder="480"
            placeholderTextColor="#666"
            keyboardType="numeric"
            editable={!isActive}
          />

          <Text style={styles.label}>Volume: {volume}%</Text>
          <Slider
            style={styles.slider}
            minimumValue={0}
            maximumValue={100}
            step={1}
            value={volume}
            onValueChange={handleVolumeChange}
            minimumTrackTintColor="#4cc9f0"
            maximumTrackTintColor="#333"
            thumbTintColor="#4cc9f0"
          />

          <TouchableOpacity
            style={styles.toggleRow}
            onPress={() => setLogScaling(!logScaling)}>
            <Text style={styles.label}>Logarithmic Volume</Text>
            <View
              style={[
                styles.toggle,
                logScaling ? styles.toggleOn : styles.toggleOff,
              ]}>
              <Text style={styles.toggleText}>
                {logScaling ? 'ON' : 'OFF'}
              </Text>
            </View>
          </TouchableOpacity>

          <TouchableOpacity
            style={styles.toggleRow}
            onPress={() => !isActive && setMuteLocal(!muteLocal)}
            disabled={isActive}>
            <Text style={styles.label}>Mute Local Audio</Text>
            <View
              style={[
                styles.toggle,
                muteLocal ? styles.toggleOn : styles.toggleOff,
              ]}>
              <Text style={styles.toggleText}>
                {muteLocal ? 'ON' : 'OFF'}
              </Text>
            </View>
          </TouchableOpacity>
        </View>

        <View style={styles.card}>
          <Text style={styles.sectionTitle}>Protocol</Text>

          <TouchableOpacity
            style={styles.toggleRow}
            onPress={() => !isActive && setPacketPacing(!packetPacing)}
            disabled={isActive}>
            <Text style={styles.label}>Packet Pacing</Text>
            <View
              style={[
                styles.toggle,
                packetPacing ? styles.toggleOn : styles.toggleOff,
              ]}>
              <Text style={styles.toggleText}>
                {packetPacing ? 'ON' : 'OFF'}
              </Text>
            </View>
          </TouchableOpacity>

          <Text style={styles.label}>Repeat Packets</Text>
          <TextInput
            style={styles.input}
            value={repeatPackets}
            onChangeText={setRepeatPackets}
            placeholder="1"
            placeholderTextColor="#666"
            keyboardType="numeric"
            editable={!isActive}
          />

          <TouchableOpacity
            style={styles.toggleRow}
            onPress={() => setVerboseLogging(!verboseLogging)}>
            <Text style={styles.label}>Verbose Logging</Text>
            <View
              style={[
                styles.toggle,
                verboseLogging ? styles.toggleOn : styles.toggleOff,
              ]}>
              <Text style={styles.toggleText}>
                {verboseLogging ? 'ON' : 'OFF'}
              </Text>
            </View>
          </TouchableOpacity>
        </View>

        <View style={styles.statusContainer}>
          <View
            style={[
              styles.statusDot,
              status === 'streaming'
                ? styles.statusStreaming
                : status === 'requesting'
                  ? styles.statusRequesting
                  : status === 'error'
                    ? styles.statusError
                    : styles.statusIdle,
            ]}
          />
          <Text style={styles.statusText}>
            {status === 'idle' && 'Ready'}
            {status === 'requesting' && 'Requesting permissions...'}
            {status === 'streaming' && `Streaming to ${host}:${port}`}
            {status === 'error' && `Error: ${error}`}
          </Text>
        </View>

        <TouchableOpacity
          style={[
            styles.button,
            status === 'streaming' ? styles.buttonStop : styles.buttonStart,
          ]}
          onPress={handleToggle}
          disabled={status === 'requesting'}>
          <Text style={styles.buttonText}>
            {status === 'streaming' ? 'Stop' : 'Start'}
          </Text>
        </TouchableOpacity>

        <View style={styles.logCard}>
          <View style={styles.logHeader}>
            <Text style={styles.sectionTitle}>Log</Text>
            <View style={styles.logActions}>
              <TouchableOpacity
                onPress={() => {
                  const text = logs
                    .map(e => `${formatTime(e.timestamp)} [${e.level}] ${e.message}`)
                    .join('\n');
                  Clipboard.setString(text);
                }}
                style={styles.logActionButton}>
                <Text style={styles.clearText}>Copy All</Text>
              </TouchableOpacity>
              <TouchableOpacity onPress={clearLogs} style={styles.logActionButton}>
                <Text style={styles.clearText}>Clear</Text>
              </TouchableOpacity>
            </View>
          </View>
          <ScrollView
            ref={logScrollRef}
            style={styles.logScroll}
            nestedScrollEnabled>
            {logs.length === 0 && (
              <Text style={styles.logEmpty}>No log entries yet</Text>
            )}
            {logs.map((entry, i) => (
              <Text
                key={`${entry.timestamp}-${i}`}
                selectable
                style={[
                  styles.logEntry,
                  entry.level === 'error'
                    ? styles.logError
                    : entry.level === 'warn'
                      ? styles.logWarn
                      : styles.logInfo,
                ]}>
                <Text style={styles.logTime}>{formatTime(entry.timestamp)}</Text>
                {' '}
                {entry.message}
              </Text>
            ))}
          </ScrollView>
        </View>
      </ScrollView>
    </SafeAreaView>
  );
}

const styles = StyleSheet.create({
  container: {
    flex: 1,
    backgroundColor: '#1a1a2e',
  },
  scrollContent: {
    padding: 20,
    paddingBottom: 40,
  },
  title: {
    fontSize: 28,
    fontWeight: 'bold',
    color: '#e0e0e0',
    textAlign: 'center',
    marginTop: 10,
  },
  subtitle: {
    fontSize: 14,
    color: '#888',
    textAlign: 'center',
    marginBottom: 24,
  },
  card: {
    backgroundColor: '#16213e',
    borderRadius: 12,
    padding: 16,
    marginBottom: 16,
  },
  sectionTitle: {
    fontSize: 16,
    fontWeight: '600',
    color: '#4cc9f0',
    marginBottom: 12,
  },
  label: {
    fontSize: 13,
    color: '#aaa',
    marginBottom: 4,
    marginTop: 8,
  },
  input: {
    backgroundColor: '#0f3460',
    borderRadius: 8,
    paddingHorizontal: 12,
    paddingVertical: 10,
    color: '#e0e0e0',
    fontSize: 15,
  },
  toggleRow: {
    flexDirection: 'row',
    justifyContent: 'space-between',
    alignItems: 'center',
    marginTop: 8,
  },
  toggle: {
    paddingHorizontal: 14,
    paddingVertical: 6,
    borderRadius: 16,
  },
  toggleOn: {
    backgroundColor: '#4cc9f0',
  },
  toggleOff: {
    backgroundColor: '#444',
  },
  toggleText: {
    fontSize: 12,
    fontWeight: 'bold',
    color: '#fff',
  },
  slider: {
    width: '100%',
    height: 40,
    marginTop: 4,
  },
  statusContainer: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'center',
    marginVertical: 20,
  },
  statusDot: {
    width: 10,
    height: 10,
    borderRadius: 5,
    marginRight: 8,
  },
  statusIdle: {
    backgroundColor: '#666',
  },
  statusRequesting: {
    backgroundColor: '#f0a500',
  },
  statusStreaming: {
    backgroundColor: '#00c853',
  },
  statusError: {
    backgroundColor: '#ff1744',
  },
  statusText: {
    color: '#ccc',
    fontSize: 14,
  },
  button: {
    borderRadius: 12,
    paddingVertical: 16,
    alignItems: 'center',
  },
  buttonStart: {
    backgroundColor: '#4cc9f0',
  },
  buttonStop: {
    backgroundColor: '#e63946',
  },
  buttonText: {
    fontSize: 18,
    fontWeight: 'bold',
    color: '#fff',
  },
  logCard: {
    backgroundColor: '#0d1117',
    borderRadius: 12,
    padding: 12,
    marginTop: 20,
    borderWidth: 1,
    borderColor: '#21262d',
  },
  logHeader: {
    flexDirection: 'row',
    justifyContent: 'space-between',
    alignItems: 'center',
    marginBottom: 8,
  },
  logActions: {
    flexDirection: 'row',
    gap: 12,
  },
  logActionButton: {
    paddingHorizontal: 4,
  },
  clearText: {
    color: '#4cc9f0',
    fontSize: 13,
  },
  logScroll: {
    maxHeight: 240,
  },
  logEmpty: {
    color: '#555',
    fontSize: 12,
    fontStyle: 'italic',
    textAlign: 'center',
    paddingVertical: 16,
  },
  logEntry: {
    fontSize: 11,
    fontFamily: 'monospace',
    paddingVertical: 2,
    lineHeight: 16,
  },
  logTime: {
    color: '#666',
  },
  logInfo: {
    color: '#8b949e',
  },
  logWarn: {
    color: '#d29922',
  },
  logError: {
    color: '#f85149',
  },
});

export default App;

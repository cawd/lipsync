import { StatusBar } from 'expo-status-bar';
import { useState } from 'react';
import { useReducedMotion } from 'react-native-reanimated';
import { initialWindowMetrics, SafeAreaProvider, type Metrics } from 'react-native-safe-area-context';
import { CaptureScreen } from './screens/CaptureScreen';
import { EnvironmentContext, useSystemEnvironment, type Environment } from './state/environment';
import { defaultSource, SessionContext, useCreateSession, type Source } from './state/session';
import { useMarkHealthy } from './updates';

interface Props {
  /** Overrides for previews and tests. */
  source?: Source;
  environment?: Partial<Environment>;
  metrics?: Metrics;
}

export default function App({ source, environment, metrics }: Props) {
  useMarkHealthy();
  const [chosen] = useState(() => source ?? defaultSource());
  const session = useCreateSession(chosen);
  const system = useSystemEnvironment(useReducedMotion(), chosen.bindings.core.info.capabilities);
  const value = environment ? { ...system, ...environment } : system;
  return (
    <SafeAreaProvider initialMetrics={metrics ?? initialWindowMetrics}>
      <StatusBar style={value.scheme === 'light' ? 'dark' : 'light'} />
      <SessionContext.Provider value={session}>
        <EnvironmentContext.Provider value={value}>
          <CaptureScreen />
        </EnvironmentContext.Provider>
      </SessionContext.Provider>
    </SafeAreaProvider>
  );
}

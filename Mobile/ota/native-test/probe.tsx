// Stand-in app for e2e.cjs. It obeys manifest extra.lipsync.probe and
// exchanges JSON files with the test through its Documents folder.
import { UpdateBoundary, useMarkHealthy } from '../../src/updates';
import { registerRootComponent } from 'expo';
import { File, Paths } from 'expo-file-system';
import { useEffect } from 'react';
import { Image, Text, View } from 'react-native';
import { mocked, updates } from 'lipsync';

const file = (name: string) => new File(Paths.document, name);
const read = (name: string) => {
  const f = file(name);
  if (!f.exists) return null;
  const text = f.textSync();
  f.delete();
  return text;
};
const write = (name: string, value: unknown) => {
  const f = file(name);
  if (!f.exists) f.create();
  f.writeSync(JSON.stringify(value));
};

const status = updates.getStatus();
const mode = String(status.extra.probe ?? (status.embedded ? read('probe-embedded') : null) ?? 'healthy');
const events: string[] = [];
write('probe-launch.json', { status, mocked: mocked.updates, mode, at: Date.now() });

if (mode === 'crash-load') throw new Error('probe crash while loading');

function Healthy() {
  useMarkHealthy();
  return null;
}

function Probe() {
  useEffect(() => {
    if (mode === 'crash-late') setTimeout(() => { throw new Error('probe crash after render'); }, 500);
    if (mode === 'fatal') setTimeout(() => updates.reportFatal('probe fatal'), 500);
    const sub = updates.addListener('onStatus', (s) => { events.push(s.state); write('probe-events.json', events); });
    const timer = setInterval(async () => {
      const command = read('probe-command');
      if (command === 'fatal') updates.reportFatal('probe fatal on demand');
      if (command === 'status') write('probe-reply.json', updates.getStatus());
      if (command === 'check') write('probe-reply.json', await updates.check());
      if (command === 'apply') write('probe-reply.json', { applied: await updates.applyNow() });
    }, 200);
    return () => { clearInterval(timer); sub.remove(); };
  }, []);
  if (mode === 'crash-render') throw new Error('probe crash while rendering');
  return (
    <View style={{ flex: 1, backgroundColor: '#000', alignItems: 'center', justifyContent: 'center' }}>
      {mode === 'healthy' && <Healthy />}
      <Image source={require('./probe.png')} style={{ width: 40, height: 40 }} />
      <Text style={{ color: '#fff', fontSize: 24 }}>{String(status.extra.message ?? 'embedded')}</Text>
    </View>
  );
}

registerRootComponent(() => (
  <UpdateBoundary>
    <Probe />
  </UpdateBoundary>
));

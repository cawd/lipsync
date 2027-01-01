import { StyleSheet, Text, View } from 'react-native';
import { core } from 'lipsync';
import { useMarkHealthy } from './updates';

// Placeholder. The real interface replaces this file.
export default function App() {
  useMarkHealthy();
  return (
    <View style={styles.root}>
      <Text style={styles.text}>{core.info.appName}</Text>
    </View>
  );
}

const styles = StyleSheet.create({
  root: { flex: 1, backgroundColor: '#000', alignItems: 'center', justifyContent: 'center' },
  text: { color: '#fff' },
});

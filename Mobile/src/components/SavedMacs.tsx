import { Pressable, ScrollView, StyleSheet, View } from 'react-native';
import { useEnvironment, usePalette } from '../state/environment';
import type { MacRow } from '../state/model';
import { useSession } from '../state/session';
import { strings } from '../strings';
import { theme } from '../theme';
import { NativeMenu } from './NativeMenu';
import { Icon, Label } from './primitives';

const m = theme.macs;

/** Saved Macs. A tap connects, and each row's menu forgets that Mac. */
export function SavedMacs({ rows }: { rows: MacRow[] }) {
  const { run } = useSession();
  const { largeType } = useEnvironment();
  const colors = usePalette();
  const a11y = strings.accessibility;
  const list = rows.map((row, i) => (
    <View key={row.id} style={[styles.row, i > 0 && { borderTopWidth: StyleSheet.hairlineWidth, borderTopColor: colors.separator }]}>
      <Pressable
        accessibilityRole="button" accessibilityLabel={a11y.connectTo(row.name)}
        onPress={() => run(row.connect.command, row.connect.mac)}
        style={({ pressed }) => [styles.connect, pressed && { opacity: theme.button.plainPressedOpacity }]}
      >
        <Icon name="mac" font="status" color={colors.primary} />
        <Label font="macName" color={colors.primary} numberOfLines={largeType ? 3 : 1} style={styles.name}>{row.name}</Label>
        <Label font="status" color={colors.primary}>{strings.actions.connect}</Label>
      </Pressable>
      <NativeMenu actions={row.options} onSelect={run} label={a11y.optionsFor(row.name)}>
        <View style={styles.more} collapsable={false}><Icon name="more" /></View>
      </NativeMenu>
    </View>
  ));
  return (
    <View style={[styles.list, { backgroundColor: colors.surface }]}>
      {!largeType && rows.length > m.visible ? (
        <ScrollView style={{ maxHeight: m.rowHeight * (m.visible + 0.5) }}>{list}</ScrollView>
      ) : list}
    </View>
  );
}

const styles = StyleSheet.create({
  list: { alignSelf: 'stretch', borderRadius: m.radius, borderCurve: 'continuous', overflow: 'hidden' },
  row: { flexDirection: 'row', alignItems: 'center' },
  connect: { flex: 1, flexDirection: 'row', alignItems: 'center', gap: m.gap, minHeight: m.rowHeight, paddingLeft: m.padding, paddingVertical: 8 },
  name: { flex: 1, textAlign: 'left' },
  more: { width: 48, height: m.rowHeight, alignItems: 'center', justifyContent: 'center' },
});

import { useEffect, useRef, useState } from 'react';
import { PanResponder, Pressable, ScrollView, StyleSheet, View } from 'react-native';
import Animated, { useAnimatedStyle, useSharedValue } from 'react-native-reanimated';
import { isFullSwipe, reveal, settle, startsSwipe } from '../gestures/swipeRow';
import { smooth } from '../motion/animation';
import { useEnvironment, usePalette, useTypeSize } from '../state/environment';
import type { Action, MacRow } from '../state/model';
import { useSession } from '../state/session';
import { strings } from '../strings';
import { fontSize, theme } from '../theme';
import { hidden, Icon, Label } from './primitives';

const m = theme.macs;

function Row({ row, open, setOpen }: { row: MacRow; open: boolean; setOpen: (open: boolean) => void }) {
  const { run, bindings } = useSession();
  const { largeType, reduceMotion } = useEnvironment();
  const colors = usePalette();
  const x = useSharedValue(0);
  const drag = useRef({ from: 0, width: 320, full: false, active: false });
  const forget = () => run(row.forget.command, row.forget.mac);
  const move = (to: number) => { x.value = reduceMotion ? to : smooth(to, m.settle); };

  // The responder is made once and reads the latest props from here.
  const latest = useRef({ open, setOpen, forget, move });
  latest.current = { open, setOpen, forget, move };

  useEffect(() => { if (!drag.current.active) latest.current.move(open ? m.action : 0); }, [open]);

  const [pan] = useState(() => PanResponder.create({
    onMoveShouldSetPanResponderCapture: (_, g) => startsSwipe(g.dx, g.dy),
    onPanResponderTerminationRequest: () => false,
    onPanResponderGrant: () => {
      Object.assign(drag.current, { from: latest.current.open ? m.action : 0, full: false, active: true });
    },
    onPanResponderMove: (_, g) => {
      const d = drag.current;
      const next = reveal(d.from, g.dx, d.width);
      x.value = next;
      const full = isFullSwipe(next, d.width);
      if (full !== d.full) {
        d.full = full;
        bindings.core.haptic('light', 0.6);
      }
    },
    onPanResponderRelease: (_, g) => {
      const d = drag.current;
      const { setOpen, forget, move } = latest.current;
      d.active = false;
      const to = settle(reveal(d.from, g.dx, d.width), g.vx, d.width);
      move(to === 'open' ? m.action : 0);
      setOpen(to === 'open');
      if (to === 'forget') forget();
    },
    onPanResponderTerminate: () => {
      drag.current.active = false;
      latest.current.move(latest.current.open ? m.action : 0);
    },
  }));

  const slide = useAnimatedStyle(() => ({ transform: [{ translateX: -x.value }] }));
  const under = useAnimatedStyle(() => ({ width: Math.max(0, x.value) }));
  const close = () => { move(0); setOpen(false); };

  return (
    <View
      testID={`mac-${row.id}`} style={styles.cell} {...pan.panHandlers}
      onLayout={({ nativeEvent }) => { drag.current.width = nativeEvent.layout.width; }}
    >
      <Animated.View style={[styles.under, { backgroundColor: colors.destructive }, under]} {...hidden}>
        <Pressable testID={`forget-${row.id}`} style={styles.forget} onPress={() => { close(); forget(); }}>
          <View style={styles.forgetLabel}>
            <Label font="status" color="#FFFFFF" numberOfLines={1}>{strings.actions.forget}</Label>
          </View>
        </Pressable>
      </Animated.View>
      <Animated.View style={[{ backgroundColor: colors.surface }, slide]}>
        <Pressable
          accessibilityRole="button" accessibilityLabel={strings.accessibility.connectTo(row.name)}
          accessibilityActions={[{ name: 'forget', label: row.forget.label }]}
          onAccessibilityAction={({ nativeEvent }) => { if (nativeEvent.actionName === 'forget') forget(); }}
          onPress={() => (open ? close() : run(row.connect.command, row.connect.mac))}
          style={({ pressed }) => [styles.row, pressed && { backgroundColor: colors.pressed }]}
        >
          <Icon name="mac" font="macName" color={colors.primary} />
          <Label font="macName" color={colors.primary} numberOfLines={largeType ? 3 : 1} style={styles.name}>{row.name}</Label>
        </Pressable>
      </Animated.View>
    </View>
  );
}

function Divider() {
  const { separator } = usePalette();
  const inset = m.padding + fontSize(theme.fonts.macName, useTypeSize()) * theme.symbols.mac.width + m.gap;
  return <View style={[styles.divider, { backgroundColor: separator, marginLeft: inset }]} />;
}

/** Saved Macs. A tap connects and a swipe left reveals Forget. */
export function SavedMacs({ rows, add }: { rows: MacRow[]; add: Action }) {
  const { run } = useSession();
  const { largeType } = useEnvironment();
  const colors = usePalette();
  const [open, setOpen] = useState<string | null>(null);
  const list = rows.map((row, i) => (
    <View key={row.id}>
      {i > 0 && <Divider />}
      <Row row={row} open={open === row.id} setOpen={(on) => setOpen((now) => (on ? row.id : now === row.id ? null : now))} />
    </View>
  ));
  return (
    <View style={[styles.list, { backgroundColor: colors.surface }]}>
      {!largeType && rows.length > m.visible ? (
        <ScrollView style={{ maxHeight: m.rowHeight * (m.visible + 0.5) }}>{list}</ScrollView>
      ) : list}
      <Divider />
      <Pressable
        accessibilityRole="button" accessibilityLabel={add.label} onPress={() => run(add.command)}
        style={({ pressed }) => [styles.row, pressed && { backgroundColor: colors.pressed }]}
      >
        <Icon name="add" font="macName" />
        <Label font="macName" style={styles.name}>{add.label}</Label>
      </Pressable>
    </View>
  );
}

const styles = StyleSheet.create({
  list: { alignSelf: 'stretch', borderRadius: m.radius, borderCurve: 'continuous', overflow: 'hidden' },
  cell: { overflow: 'hidden' },
  row: { flexDirection: 'row', alignItems: 'center', gap: m.gap, minHeight: m.rowHeight, paddingHorizontal: m.padding, paddingVertical: 8 },
  name: { flex: 1, textAlign: 'left' },
  divider: { height: StyleSheet.hairlineWidth },
  under: { position: 'absolute', top: 0, bottom: 0, right: 0, overflow: 'hidden' },
  forget: { flex: 1, justifyContent: 'center', alignItems: 'flex-start' },
  forgetLabel: { width: m.action, alignItems: 'center' },
});

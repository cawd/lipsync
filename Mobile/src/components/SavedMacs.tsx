import { LinearGradient } from 'expo-linear-gradient';
import { useEffect, useRef, useState } from 'react';
import { PanResponder, Pressable, StyleSheet, View } from 'react-native';
import Animated, { useAnimatedStyle, useSharedValue } from 'react-native-reanimated';
import { isFullSwipe, listWindow, reveal, settle, startsSwipe } from '../gestures/swipeRow';
import { smooth } from '../motion/animation';
import { useEnvironment, usePalette, useTypeSize } from '../state/environment';
import type { Action, MacRow } from '../state/model';
import { useSession } from '../state/session';
import { strings } from '../strings';
import { defaultTypeSize, fontSize, lineBox, theme } from '../theme';
import { LockableScrollView, useScrollLock } from './LockableScrollView';
import { hidden, Icon, Label } from './primitives';

const m = theme.macs;

/** Row and action sizes that follow Dynamic Type. */
function useSizes() {
  const size = useTypeSize();
  const row = Math.max(m.rowHeight, Math.round(lineBox(theme.fonts.macName, size) + 2 * m.inset));
  const grow = fontSize(theme.fonts.status, size) / fontSize(theme.fonts.status, defaultTypeSize);
  return { row, radius: row / 2, action: Math.round(m.action * Math.min(grow, 1.5)) };
}

function Row({ row, width, measured, open, setOpen }: { row: MacRow; width: number; measured: boolean; open: boolean; setOpen: (open: boolean) => void }) {
  const { run, bindings } = useSession();
  const { largeType, reduceMotion } = useEnvironment();
  const colors = usePalette();
  const sizes = useSizes();
  const lock = useScrollLock();
  const capsule = Math.min(sizes.action, width * 0.5);
  const rest = capsule + m.actionGap;
  const x = useSharedValue(0);
  const drag = useRef({ from: 0, full: false, active: false });
  const forget = () => run(row.forget.command, row.forget.mac);
  const move = (to: number) => { x.value = reduceMotion ? to : smooth(to, m.settle); };

  // The responder is made once and reads the latest props from here.
  const latest = useRef({ open, setOpen, forget, move, width, rest });
  latest.current = { open, setOpen, forget, move, width, rest };

  useEffect(() => { if (!drag.current.active) latest.current.move(open ? rest : 0); }, [open, rest]);
  // A row removed mid-swipe must not leave scrolling off.
  useEffect(() => () => { if (drag.current.active) lock(false); }, [lock]);

  const [pan] = useState(() => PanResponder.create({
    onMoveShouldSetPanResponderCapture: (_, g) => startsSwipe(g.dx, g.dy),
    onPanResponderTerminationRequest: () => false,
    onPanResponderGrant: () => {
      Object.assign(drag.current, { from: latest.current.open ? latest.current.rest : 0, full: false, active: true });
      lock(true);
    },
    onPanResponderMove: (_, g) => {
      const d = drag.current;
      const { width, rest } = latest.current;
      const next = reveal(d.from, g.dx, width);
      x.value = next;
      const full = isFullSwipe(next, width, rest);
      if (full !== d.full) {
        d.full = full;
        bindings.core.haptic('light', 0.6);
      }
    },
    onPanResponderRelease: (_, g) => {
      const d = drag.current;
      const { setOpen, forget, move, width, rest } = latest.current;
      d.active = false;
      lock(false);
      const to = settle(reveal(d.from, g.dx, width), g.vx, width, rest);
      move(to === 'open' ? rest : 0);
      setOpen(to === 'open');
      if (to === 'forget') forget();
    },
    onPanResponderTerminate: () => {
      drag.current.active = false;
      lock(false);
      latest.current.move(latest.current.open ? latest.current.rest : 0);
    },
  }));

  const { radius, row: side } = sizes;
  // The row gives up width to the action, so both stay whole capsules.
  const shrink = useAnimatedStyle(() => ({
    marginRight: Math.min(x.value, width - radius),
    opacity: Math.max(0, Math.min(1, (width - x.value - radius) / radius)),
  }));
  // The action starts as a circle that grows in, then stretches into a capsule.
  const grow = useAnimatedStyle(() => {
    const space = Math.max(0, x.value - m.actionGap);
    const shown = Math.min(1, space / side);
    return {
      width: Math.max(side, space),
      opacity: Math.min(1, shown * 1.5),
      transform: [{ scale: 0.4 + 0.6 * shown }],
    };
  });
  const label = useAnimatedStyle(() => ({
    opacity: Math.max(0, Math.min(1, (x.value / rest - 0.5) * 2.5)),
    transform: [{ translateX: Math.min(0, (x.value - rest) / 2) }],
  }));
  const close = () => { move(0); setOpen(false); };

  return (
    <View testID={`mac-${row.id}`} {...pan.panHandlers}>
      <Animated.View style={[styles.under, { backgroundColor: colors.destructive, borderRadius: radius }, grow]} {...hidden}>
        <Pressable testID={`forget-${row.id}`} style={styles.forget} onPress={() => { close(); forget(); }}>
          <Animated.View style={[styles.forgetLabel, { width: capsule }, label]}>
            {!largeType && <Icon name="forget" font="status" color="#FFFFFF" />}
            <Label font="status" color="#FFFFFF" numberOfLines={1} adjustsFontSizeToFit minimumFontScale={0.5} style={styles.forgetText}>{strings.actions.forget}</Label>
          </Animated.View>
        </Pressable>
      </Animated.View>
      <Animated.View style={[styles.shape, { backgroundColor: colors.surface, borderRadius: radius }, shrink]}>
        <Pressable
          accessibilityRole="button" accessibilityLabel={strings.accessibility.connectTo(row.name)}
          accessibilityActions={[{ name: 'forget', label: row.forget.label }]}
          onAccessibilityAction={({ nativeEvent }) => { if (nativeEvent.actionName === 'forget') forget(); }}
          onPress={() => (open ? close() : run(row.connect.command, row.connect.mac))}
          style={({ pressed }) => pressed && { backgroundColor: colors.pressed }}
        >
          <View style={[styles.row, { width: measured ? width : undefined, minHeight: sizes.row }]}>
            <Icon name="mac" font="macName" color={colors.primary} />
            <Label font="macName" color={colors.primary} numberOfLines={largeType ? 3 : 1} style={styles.name}>{row.name}</Label>
          </View>
        </Pressable>
      </Animated.View>
    </View>
  );
}

/** Softens the edge where rows scroll out of view. */
function Fade({ edge }: { edge: 'top' | 'bottom' }) {
  const { background } = usePalette();
  const clear = `${background}00`;
  return (
    <LinearGradient
      pointerEvents="none" colors={edge === 'top' ? [background, clear] : [clear, background]}
      style={[styles.fade, { [edge]: 0 }]}
    />
  );
}

/** Saved Macs. A tap connects and a swipe left reveals Forget. A long list scrolls in place. */
export function SavedMacs({ rows, add, room }: { rows: MacRow[]; add: Action; room?: number }) {
  const { run } = useSession();
  const sizes = useSizes();
  const [open, setOpen] = useState<string | null>(null);
  const [width, setWidth] = useState<number | null>(null);
  const [edges, setEdges] = useState({ top: false, bottom: true });
  const window = room === undefined ? null : listWindow(rows.length, sizes.row, room - sizes.row - m.spacing);
  const list = rows.map((row) => (
    <Row key={row.id} row={row} width={width ?? theme.controls.maxWidth} measured={width !== null} open={open === row.id} setOpen={(on) => setOpen((now) => (on ? row.id : now === row.id ? null : now))} />
  ));
  return (
    <View style={styles.list} onLayout={({ nativeEvent }) => setWidth(nativeEvent.layout.width)}>
      {window === null ? list : (
        <View>
          <LockableScrollView
            testID="macs-scroll" style={{ height: window }} contentContainerStyle={styles.rows}
            showsVerticalScrollIndicator={false} showsHorizontalScrollIndicator={false} scrollEventThrottle={32} onScrollBeginDrag={() => setOpen(null)}
            onScroll={({ nativeEvent: { contentOffset, contentSize, layoutMeasurement } }) => {
              const top = contentOffset.y > 2;
              const bottom = contentOffset.y < contentSize.height - layoutMeasurement.height - 2;
              setEdges((now) => (now.top === top && now.bottom === bottom ? now : { top, bottom }));
            }}
          >
            {list}
          </LockableScrollView>
          {edges.top && <Fade edge="top" />}
          {edges.bottom && <Fade edge="bottom" />}
        </View>
      )}
      <Pressable
        accessibilityRole="button" accessibilityLabel={add.label} onPress={() => run(add.command)}
        style={({ pressed }) => [styles.row, { minHeight: sizes.row }, pressed && { opacity: theme.button.plainPressedOpacity }]}
      >
        <Icon name="add" font="macName" />
        <Label font="macName" style={styles.name}>{add.label}</Label>
      </Pressable>
    </View>
  );
}

const styles = StyleSheet.create({
  list: { alignSelf: 'stretch', gap: m.spacing },
  rows: { gap: m.spacing },
  shape: { overflow: 'hidden' },
  row: { flexDirection: 'row', alignItems: 'center', gap: m.gap, paddingHorizontal: m.padding, paddingVertical: m.inset - 4 },
  name: { flex: 1, textAlign: 'left' },
  under: { position: 'absolute', top: 0, bottom: 0, right: 0, overflow: 'hidden', transformOrigin: 'right center' },
  forget: { flex: 1, justifyContent: 'center', alignItems: 'flex-start' },
  forgetLabel: { flexDirection: 'row', justifyContent: 'center', alignItems: 'center', gap: m.actionIconGap, paddingHorizontal: m.actionGap },
  forgetText: { flexShrink: 1 },
  fade: { position: 'absolute', left: 0, right: 0, height: m.fade },
});

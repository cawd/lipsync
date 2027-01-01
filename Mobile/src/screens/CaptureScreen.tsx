import { useState } from 'react';
import { ScrollView, StyleSheet, useWindowDimensions, View, type ViewStyle } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';
import { Artwork } from '../components/Artwork';
import { ConnectionHeader } from '../components/ConnectionHeader';
import { Controls, PrivacyNote } from '../components/Controls';
import { LiveCaption } from '../components/LiveCaption';
import { ReadingGuide } from '../components/ReadingGuide';
import { TouchSurface } from '../components/TouchSurface';
import { ReadingLight } from '../motion/ReadingLight';
import { CappedType, useEnvironment } from '../state/environment';
import { useSnapshot } from '../state/session';
import { theme } from '../theme';
import { chooseLayout, type Layout } from './layout';
import { useStorageAlert } from './useStorageAlert';

const l = theme.layout;

export function CaptureScreen() {
  const insets = useSafeAreaInsets();
  const window = useWindowDimensions();
  const snapshot = useSnapshot();
  const { largeType } = useEnvironment();
  const [measured, setMeasured] = useState<{ width: number; height: number } | null>(null);
  useStorageAlert();

  const width = measured?.width ?? window.width - insets.left - insets.right;
  const height = measured?.height ?? window.height - insets.top - insets.bottom;
  const layout = chooseLayout(snapshot, width, height, largeType);
  const swarm = { expanded: snapshot.link.connected && snapshot.capture.tracked, live: snapshot.reading.phase === 'active' };

  return (
    <View style={styles.root}>
      <ReadingLight left={insets.left} top={insets.top} />
      <View
        testID="safe-area"
        style={{ position: 'absolute', left: insets.left, right: insets.right, top: insets.top, bottom: insets.bottom }}
        onLayout={({ nativeEvent: { layout: box } }) =>
          setMeasured((old) => (old && old.width === box.width && old.height === box.height ? old : { width: box.width, height: box.height }))}
      >
        {layout.connected && <TouchSurface />}
        {layout.kind === 'scroll' ? (
          <ScrollView
            testID="layout-scroll"
            // Content scrolls on under the status bar and home indicator.
            style={{ flex: 1, marginTop: -insets.top, marginBottom: -insets.bottom }}
            alwaysBounceVertical={false}
            contentInsetAdjustmentBehavior="never"
            scrollIndicatorInsets={{ top: insets.top, bottom: insets.bottom }}
            contentContainerStyle={[styles.scroll, {
              minHeight: height + insets.top + insets.bottom,
              paddingTop: l.scrollPadding + insets.top,
              paddingBottom: l.scrollPadding + insets.bottom,
            }]}
          >
            <ConnectionHeader />
            {layout.artwork && <Artwork {...swarm} style={{ minHeight: layout.artworkMinHeight, flexGrow: 1 }} />}
            {layout.controls && <Controls />}
            <PrivacyNote />
          </ScrollView>
        ) : (
          <CappedType>
            <FixedLayout layout={layout} width={width} height={height} swarm={swarm} />
          </CappedType>
        )}
      </View>
    </View>
  );
}

/** One tree for both orientations, so the swarm stays mounted through pairing, tracking changes and rotation. */
function FixedLayout({ layout, width, height, swarm }: { layout: Layout; width: number; height: number; swarm: { expanded: boolean; live: boolean } }) {
  const wide = layout.kind === 'landscape';
  const tall = layout.fullHeightControls;
  // The native consent view must be fully visible, so in landscape it gets a full-height
  // column and the status and privacy note move above and below the swarm.
  const leftColumn: ViewStyle = { position: 'absolute', left: l.sidePaddingWide, width: (width - 2 * l.sidePaddingWide - l.columnGapWide) / 2 };

  return (
    <View testID={`layout-${layout.kind}`} style={styles.fill} pointerEvents="box-none">
      <ConnectionHeader style={[{ paddingTop: layout.headerTop }, tall && [leftColumn, { top: 0, zIndex: 1 }]]} />
      <View style={wide ? styles.row : styles.fill} pointerEvents="box-none">
        <Artwork {...swarm} centerY={layout.centerY} style={[styles.fill, tall && styles.tallArtwork]}>
          {!wide && layout.connected && (
            <LiveCaption style={{ position: 'absolute', left: 0, right: 0, bottom: 0, top: layout.captionTop }} />
          )}
        </Artwork>
        {layout.connected && (wide ? (
          <View style={styles.wideReading} pointerEvents="box-none">
            <LiveCaption centered />
            <ReadingGuide />
          </View>
        ) : (
          <ReadingGuide availableHeight={height} style={{ paddingBottom: layout.bottom }} />
        ))}
        {layout.controls && (wide ? (
          <ScrollView style={styles.fill} alwaysBounceVertical={false} contentInsetAdjustmentBehavior="never" contentContainerStyle={styles.wideControls}>
            <Controls />
          </ScrollView>
        ) : (
          <Controls style={{ paddingBottom: layout.bottom }} />
        ))}
      </View>
      {!layout.connected && (
        <PrivacyNote style={[{ paddingBottom: layout.privacyBottom }, tall && [leftColumn, { bottom: 0 }]]} />
      )}
    </View>
  );
}

const styles = StyleSheet.create({
  root: { flex: 1, backgroundColor: theme.colors.background },
  fill: { flex: 1 },
  row: { flex: 1, flexDirection: 'row', gap: l.columnGapWide, paddingHorizontal: l.sidePaddingWide },
  wideReading: { flex: 1, gap: l.wideGuideGap, paddingBottom: l.wideGuideBottom },
  wideControls: { flexGrow: 1, justifyContent: 'center', paddingVertical: l.wideControlsPadding },
  tallArtwork: { marginTop: l.headerTopWide + theme.status.minHeight, marginBottom: l.privacyBottomWide + 14 },
  scroll: { flexGrow: 1, justifyContent: 'center', gap: l.scrollGap },
});

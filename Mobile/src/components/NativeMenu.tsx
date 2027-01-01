import { Button, ContextMenu, Host, Menu, RNHostView } from '@expo/ui/swift-ui';
import { accessibilityHint, accessibilityLabel, buttonStyle, menuIndicator } from '@expo/ui/swift-ui/modifiers';
import type { ReactElement } from 'react';
import { Pressable } from 'react-native';
import { useEnvironment } from '../state/environment';
import type { Action, Command } from '../state/model';

interface Props {
  actions: Action[];
  onSelect: (command: Command) => void;
  /** When set, a tap runs this and a long press opens the menu. */
  onPress?: () => void;
  label: string;
  hint?: string;
  children: ReactElement;
}

/** Claims a long press so releasing it does not count as a tap. */
const ignore = () => {};

/** A system menu anchored to its child. Give the child a numeric `maxWidth` so long text wraps. */
export function NativeMenu({ actions, onSelect, onPress, label, hint, children }: Props) {
  const { scheme } = useEnvironment();
  const items = actions.map((action) => (
    <Button key={action.command + action.label} label={action.label} role={action.destructive ? 'destructive' : 'default'} onPress={() => onSelect(action.command)} />
  ));
  // Sized by Yoga like a plain view, the same way `@expo/ui/community/menu` does it.
  return (
    <Host colorScheme={scheme} ignoreSafeArea="all" alignment="center">
      {onPress ? (
        <ContextMenu>
          <ContextMenu.Trigger>
            <RNHostView matchContents boundedByHost>
              {/* An ordinary press, so the native interaction gate sees the touch. */}
              <Pressable onPress={onPress} onLongPress={ignore} collapsable={false}>{children}</Pressable>
            </RNHostView>
          </ContextMenu.Trigger>
          <ContextMenu.Items>{items}</ContextMenu.Items>
        </ContextMenu>
      ) : (
        <Menu
          label={<RNHostView matchContents boundedByHost>{children}</RNHostView>}
          modifiers={[buttonStyle('plain'), menuIndicator('hidden'), accessibilityLabel(label), ...(hint ? [accessibilityHint(hint)] : [])]}
        >
          {items}
        </Menu>
      )}
    </Host>
  );
}

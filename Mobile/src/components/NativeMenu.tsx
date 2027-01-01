import { Button, Host, Menu, RNHostView } from '@expo/ui/swift-ui';
import { accessibilityHint, accessibilityLabel, buttonStyle, menuIndicator } from '@expo/ui/swift-ui/modifiers';
import type { ReactElement } from 'react';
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

/** A system pull-down menu anchored to its child. */
export function NativeMenu({ actions, onSelect, onPress, label, hint, children }: Props) {
  return (
    <Host matchContents colorScheme="dark" ignoreSafeArea="all" alignment="center" style={{ maxWidth: '100%' }}>
      <Menu
        label={<RNHostView matchContents>{children}</RNHostView>}
        onPrimaryAction={onPress}
        modifiers={[buttonStyle('plain'), menuIndicator('hidden'), accessibilityLabel(label), ...(hint ? [accessibilityHint(hint)] : [])]}
      >
        {actions.map((action) => (
          <Button key={action.command + action.label} label={action.label} role={action.destructive ? 'destructive' : 'default'} onPress={() => onSelect(action.command)} />
        ))}
      </Menu>
    </Host>
  );
}

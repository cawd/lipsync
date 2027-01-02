import { Button, Host, Menu, RNHostView, Section } from '@expo/ui/swift-ui';
import { accessibilityHint, accessibilityLabel, buttonStyle, menuIndicator } from '@expo/ui/swift-ui/modifiers';
import type { ReactElement } from 'react';
import { useEnvironment } from '../state/environment';
import type { Action, Command } from '../state/model';

interface Props {
  actions: Action[];
  onSelect: (command: Command, mac?: string) => void;
  label: string;
  hint?: string;
  children: ReactElement;
}

/** A system menu anchored to its child. Give the child a numeric `maxWidth` so long text wraps. */
export function NativeMenu({ actions, onSelect, label, hint, children }: Props) {
  const { scheme } = useEnvironment();
  const item = (action: Action) => (
    <Button
      key={`${action.command}${action.mac ?? ''}${action.label}`} label={action.label}
      role={action.destructive ? 'destructive' : 'default'}
      systemImage={action.checked ? 'checkmark' : undefined}
      onPress={() => onSelect(action.command, action.mac)}
    />
  );
  const grouped = actions.filter((a) => a.group);
  const rest = actions.filter((a) => !a.group);
  // Sized by Yoga like a plain view, the same way `@expo/ui/community/menu` does it.
  return (
    <Host colorScheme={scheme} ignoreSafeArea="all" alignment="center">
      <Menu
        label={<RNHostView matchContents boundedByHost>{children}</RNHostView>}
        modifiers={[buttonStyle('plain'), menuIndicator('hidden'), accessibilityLabel(label), ...(hint ? [accessibilityHint(hint)] : [])]}
      >
        {grouped.length > 0 && <Section>{grouped.map(item)}</Section>}
        {grouped.length > 0 ? <Section>{rest.map(item)}</Section> : rest.map(item)}
      </Menu>
    </Host>
  );
}

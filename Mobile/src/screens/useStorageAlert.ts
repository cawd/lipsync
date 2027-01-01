import { useEffect, useRef } from 'react';
import { Alert } from 'react-native';
import { useSession, useSnapshot } from '../state/session';
import { strings } from '../strings';

/** Reports a pairing that couldn't be saved or removed, once per issue. */
export function useStorageAlert() {
  const issue = useSnapshot().pairing.storageIssue;
  const { bindings: { core } } = useSession();
  const shown = useRef<string | null>(null);
  const message = issue ? strings.storage[issue.code] ?? issue.message : null;

  useEffect(() => {
    if (message === shown.current) return;
    shown.current = message;
    if (message === null) return;
    Alert.alert(strings.storage.title, message, [
      { text: strings.actions.ok, onPress: () => { core.dismissStorageIssue().catch(() => {}); } },
    ]);
  }, [message, core]);
}

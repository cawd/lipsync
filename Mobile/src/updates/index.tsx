import { Component, useEffect, type ReactNode } from 'react';
import { Appearance, View } from 'react-native';
import bindings, { updates } from 'lipsync';

type Handler = (error: unknown, isFatal?: boolean) => void;
type ErrorUtilsLike = { getGlobalHandler(): Handler; setGlobalHandler(handler: Handler): void };

let reported = false;
let healthy = false;

function describe(error: unknown): string {
  if (error instanceof Error) return `${error.name}: ${error.message}`;
  try { return String(error); } catch { return 'Unknown error'; }
}

/** True when native code will recover from a fatal error. */
function guarded(): boolean {
  if (__DEV__) return false;
  try { return updates.getStatus().enabled; } catch { return false; }
}

/** Native code acts on the first report of each launch. */
export function reportFatal(error: unknown): void {
  reported = true;
  try { updates.reportFatal(describe(error)); } catch { /* The launch deadline still applies. */ }
}

/** Sends uncaught fatal errors to the native launch guard. Returns an uninstall function. */
export function installFatalHandler(utils: ErrorUtilsLike | undefined = (globalThis as { ErrorUtils?: ErrorUtilsLike }).ErrorUtils): () => void {
  if (!utils || !guarded()) return () => {};
  const previous = utils.getGlobalHandler();
  utils.setGlobalHandler((error, isFatal) => {
    if (isFatal) reportFatal(error);
    else previous(error, isFatal);
  });
  return () => utils.setGlobalHandler(previous);
}

installFatalHandler();

function backdrop(): string {
  try {
    return Appearance.getColorScheme() === 'light' && bindings.core.info.capabilities.includes('ui.appearance') ? '#fff' : '#000';
  } catch { return '#000'; }
}

/** Catches render errors and hands recovery to native code. */
export class UpdateBoundary extends Component<{ children?: ReactNode }, { error: { value: unknown } | null }> {
  state: { error: { value: unknown } | null } = { error: null };

  static getDerivedStateFromError(value: unknown) {
    return { error: { value } };
  }

  componentDidCatch(error: unknown) {
    if (guarded()) reportFatal(error);
  }

  render() {
    if (!this.state.error) return this.props.children;
    // Without the guard, keep React Native's usual handling.
    if (!guarded()) throw this.state.error.value;
    return <View style={{ flex: 1, backgroundColor: backdrop() }} />;
  }
}

/** Call once the first real screen is interactive. */
export function useMarkHealthy(): void {
  useEffect(() => {
    if (healthy) return;
    // Wait a frame so the screen is on display before it counts.
    const frame = requestAnimationFrame(() => {
      if (healthy || reported) return;
      healthy = true;
      updates.markHealthy();
    });
    return () => cancelAnimationFrame(frame);
  }, []);
}

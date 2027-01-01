import { useEffect, type ReactNode } from 'react';
import { updates } from 'lipsync';

// Stubs. The OTA workstream replaces this file and keeps both exports.
export function UpdateBoundary({ children }: { children?: ReactNode }) {
  return <>{children}</>;
}

export function useMarkHealthy(): void {
  useEffect(() => {
    updates.markHealthy();
  }, []);
}

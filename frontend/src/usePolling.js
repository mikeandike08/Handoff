import { useEffect, useRef } from 'react';

// Calls fn every `ms` while `active` is true. The next call is only scheduled
// after the previous one finishes, so slow responses never pile up.
export function usePolling(fn, ms, active = true) {
  const fnRef = useRef(fn);
  fnRef.current = fn;

  useEffect(() => {
    if (!active) return undefined;
    let stopped = false;
    let timer;
    const tick = async () => {
      try {
        await fnRef.current();
      } catch {
        // Callers handle their own errors; a failed poll just tries again
      }
      if (!stopped) timer = setTimeout(tick, ms);
    };
    tick();
    return () => {
      stopped = true;
      clearTimeout(timer);
    };
  }, [ms, active]);
}

import type { LiveMeeting } from "./bridge";

export type LiveAutoOpenDecision =
  | { action: "open"; meetingId: string; key: string }
  | { action: "mark"; key: string }
  | { action: "reset" }
  | { action: "noop" };

export interface LiveAutoOpenTrackingState {
  hydratedOnce: boolean;
  initialUnresolvedLive: boolean;
  prevLiveKey: string | null;
  hasExplicitInitialRoute: boolean;
  alreadyOpenedKey: string | null;
}

export function createLiveAutoOpenTrackingState(
  hasExplicitInitialRoute: boolean,
): LiveAutoOpenTrackingState {
  return {
    hydratedOnce: false,
    initialUnresolvedLive: false,
    prevLiveKey: null,
    hasExplicitInitialRoute,
    alreadyOpenedKey: null,
  };
}

export function advanceLiveHydrationState(
  state: LiveAutoOpenTrackingState,
  nextKey: string | null,
  liveActive: boolean,
): LiveAutoOpenTrackingState {
  if (!state.hydratedOnce) {
    return {
      ...state,
      hydratedOnce: true,
      initialUnresolvedLive: liveActive && nextKey === null,
      prevLiveKey: nextKey,
    };
  }
  if (state.initialUnresolvedLive) {
    return {
      ...state,
      initialUnresolvedLive: liveActive && nextKey === null,
      prevLiveKey: nextKey,
    };
  }
  const startedNewSession = nextKey !== null && state.prevLiveKey !== nextKey;
  return {
    ...state,
    prevLiveKey: nextKey,
    hasExplicitInitialRoute: startedNewSession ? false : state.hasExplicitInitialRoute,
  };
}

export function liveRecordingSessionKey(
  live: LiveMeeting | null | undefined,
): string | null {
  if (!live) return null;
  if (live.phase !== "starting" && live.phase !== "recording") return null;
  const id = typeof live.meetingId === "string" ? live.meetingId.trim() : "";
  return id.length > 0 ? id : null;
}

export function isLiveCaptureInProgress(
  live: LiveMeeting | null | undefined,
): boolean {
  return live?.phase === "starting" || live?.phase === "recording";
}

export function shouldApplyNativeAutoLiveRoute(params: {
  enabled: boolean | null;
  reason?: string | null;
  itemId?: string | null;
  alreadyOpenedKey?: string | null;
  hasExplicitInitialRoute: boolean;
  hasDirtyEditor: boolean;
}): boolean {
  if (params.enabled === false || params.hasExplicitInitialRoute || params.hasDirtyEditor) {
    return false;
  }
  if (
    params.reason === "auto_live" &&
    params.itemId &&
    params.alreadyOpenedKey === params.itemId
  ) {
    return false;
  }
  return true;
}

export function decideLiveMeetingAutoOpen(params: {
  live: LiveMeeting | null | undefined;
  enabled: boolean;
  alreadyOpenedKey: string | null;
  currentView: string;
  currentMeetingId: string | null;
  hasExplicitInitialRoute: boolean;
  hasDirtyEditor: boolean;
}): LiveAutoOpenDecision {
  const key = liveRecordingSessionKey(params.live);
  if (!key) {
    return params.alreadyOpenedKey !== null ? { action: "reset" } : { action: "noop" };
  }
  if (!params.enabled || params.hasExplicitInitialRoute || params.hasDirtyEditor) {
    return { action: "noop" };
  }
  if (params.alreadyOpenedKey === key) {
    return { action: "noop" };
  }
  if (params.currentView === "meeting" && params.currentMeetingId === key) {
    return { action: "mark", key };
  }
  return { action: "open", meetingId: key, key };
}

export function stepLiveMeetingAutoOpen(params: {
  state: LiveAutoOpenTrackingState;
  live: LiveMeeting | null | undefined;
  enabled: boolean;
  currentView: string;
  currentMeetingId: string | null;
  hasDirtyEditor: boolean;
}): { nextState: LiveAutoOpenTrackingState; decision: LiveAutoOpenDecision } {
  const hydrated = advanceLiveHydrationState(
    params.state,
    liveRecordingSessionKey(params.live),
    isLiveCaptureInProgress(params.live),
  );
  const decision = decideLiveMeetingAutoOpen({
    live: params.live,
    enabled: params.enabled,
    alreadyOpenedKey: hydrated.alreadyOpenedKey,
    currentView: params.currentView,
    currentMeetingId: params.currentMeetingId,
    hasExplicitInitialRoute: hydrated.hasExplicitInitialRoute,
    hasDirtyEditor: params.hasDirtyEditor,
  });
  const alreadyOpenedKey =
    decision.action === "reset"
      ? null
      : decision.action === "noop"
        ? hydrated.alreadyOpenedKey
        : decision.key;
  return { nextState: { ...hydrated, alreadyOpenedKey }, decision };
}

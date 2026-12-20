import type { MeetingDetail } from "./bridge";
import { mergeNoteField } from "./threeWayNoteMerge";

export { mergeNoteField };

export interface MeetingEditDraftInput {
  editingNotes: boolean;
  userNotesDraft: string;
  postNotesDraft: string;
  notesRev: number;
  editingTitle: boolean;
  titleDraft: string;
  titleRev: number;
}

export interface MeetingEditDraft extends MeetingEditDraftInput {
  baseUserNotes: string;
  basePostNotes: string;
}

export interface NotesBaseSnapshot {
  userNotes: string;
  postMeetingNotes: string;
}

const meetingEditDrafts = new Map<string, MeetingEditDraft>();
const activeNotesBases = new Map<string, NotesBaseSnapshot>();

export const EMPTY_MEETING_DRAFT: MeetingEditDraft = {
  editingNotes: false,
  userNotesDraft: "",
  postNotesDraft: "",
  notesRev: 0,
  editingTitle: false,
  titleDraft: "",
  titleRev: 0,
  baseUserNotes: "",
  basePostNotes: "",
};

export function getInitialMeetingDraft(id: string): MeetingEditDraft {
  return meetingEditDrafts.get(id) ?? EMPTY_MEETING_DRAFT;
}

export function setActiveNotesBase(meetingId: string, base: NotesBaseSnapshot): void {
  activeNotesBases.set(meetingId, base);
}

export function clearActiveNotesBase(meetingId: string): void {
  activeNotesBases.delete(meetingId);
}

export function clearAllMeetingEditDrafts(): void {
  meetingEditDrafts.clear();
  activeNotesBases.clear();
}

export function clearMeetingEditDraft(meetingId: string): void {
  meetingEditDrafts.delete(meetingId);
  activeNotesBases.delete(meetingId);
}

function resolveNotesDraft(
  loaded: MeetingDetail | null,
  meetingId: string,
  next: MeetingEditDraftInput,
): { editingNotes: boolean; userNotesDraft: string; postNotesDraft: string; notesRev: number } | null {
  if (!next.editingNotes) return null;
  if (loaded && loaded.id === meetingId) {
    const sameUser = next.userNotesDraft === (loaded.userNotes ?? "");
    const samePost = next.postNotesDraft === (loaded.postMeetingNotes ?? "");
    if (sameUser && samePost) return null;
  }
  return {
    editingNotes: true,
    userNotesDraft: next.userNotesDraft,
    postNotesDraft: next.postNotesDraft,
    notesRev: next.notesRev,
  };
}

function resolveTitleDraft(
  loaded: MeetingDetail | null,
  meetingId: string,
  next: MeetingEditDraftInput,
): { editingTitle: boolean; titleDraft: string; titleRev: number } | null {
  if (!next.editingTitle) return null;
  if (loaded && loaded.id === meetingId && next.titleDraft === loaded.title) return null;
  return { editingTitle: true, titleDraft: next.titleDraft, titleRev: next.titleRev };
}

function loadedNotesBase(loaded: MeetingDetail | null, meetingId: string): NotesBaseSnapshot {
  if (!loaded || loaded.id !== meetingId) {
    return { userNotes: "", postMeetingNotes: "" };
  }
  return {
    userNotes: loaded.userNotes ?? "",
    postMeetingNotes: loaded.postMeetingNotes ?? "",
  };
}

function pickDraftBase(
  meetingId: string,
  loaded: MeetingDetail | null,
  base?: NotesBaseSnapshot,
): NotesBaseSnapshot {
  const saved = meetingEditDrafts.get(meetingId);
  if (saved?.editingNotes) {
    return { userNotes: saved.baseUserNotes, postMeetingNotes: saved.basePostNotes };
  }
  const active = activeNotesBases.get(meetingId);
  if (active) return active;
  if (base) return base;
  return loadedNotesBase(loaded, meetingId);
}

export function getEffectiveNotesBase(
  meetingId: string,
  loaded: MeetingDetail | null,
): NotesBaseSnapshot {
  return pickDraftBase(meetingId, loaded);
}

export function getEffectiveExpectedNotesBase(
  meetingId: string,
  loaded: MeetingDetail | null,
  userNotesDraft: string,
  postNotesDraft: string,
): NotesBaseSnapshot {
  const base = pickDraftBase(meetingId, loaded);
  const serverSnap = loadedNotesBase(loaded, meetingId);
  return {
    userNotes: serverSnap.userNotes === userNotesDraft ? serverSnap.userNotes : base.userNotes,
    postMeetingNotes:
      serverSnap.postMeetingNotes === postNotesDraft ? serverSnap.postMeetingNotes : base.postMeetingNotes,
  };
}

export function syncMatchedNotesBase(
  meetingId: string,
  latest: MeetingDetail,
  userNotesDraft: string,
  postNotesDraft: string,
): void {
  const prev = pickDraftBase(meetingId, latest);
  const serverSnap = loadedNotesBase(latest, meetingId);
  const nextBase: NotesBaseSnapshot = {
    userNotes: serverSnap.userNotes === userNotesDraft ? serverSnap.userNotes : prev.userNotes,
    postMeetingNotes:
      serverSnap.postMeetingNotes === postNotesDraft ? serverSnap.postMeetingNotes : prev.postMeetingNotes,
  };
  activeNotesBases.set(meetingId, nextBase);
  const curDraft = meetingEditDrafts.get(meetingId);
  if (curDraft) {
    meetingEditDrafts.set(meetingId, {
      ...curDraft,
      baseUserNotes: nextBase.userNotes,
      basePostNotes: nextBase.postMeetingNotes,
    });
  }
}

function resolveNotesFields(
  notes: { editingNotes: boolean; userNotesDraft: string; postNotesDraft: string; notesRev: number } | null,
  fallbackRev: number,
) {
  if (!notes) {
    return { editingNotes: false, userNotesDraft: "", postNotesDraft: "", notesRev: fallbackRev };
  }
  return notes;
}

function resolveTitleFields(
  title: { editingTitle: boolean; titleDraft: string; titleRev: number } | null,
  fallbackRev: number,
) {
  if (!title) {
    return { editingTitle: false, titleDraft: "", titleRev: fallbackRev };
  }
  return title;
}

export function computeMeetingDraft(
  meetingId: string,
  loaded: MeetingDetail | null,
  next: MeetingEditDraftInput,
  base?: NotesBaseSnapshot,
): MeetingEditDraft | null {
  const notes = resolveNotesDraft(loaded, meetingId, next);
  const title = resolveTitleDraft(loaded, meetingId, next);
  if (!notes && !title) return null;
  const resolvedBase = base ?? loadedNotesBase(loaded, meetingId);
  return {
    ...resolveNotesFields(notes, next.notesRev),
    ...resolveTitleFields(title, next.titleRev),
    baseUserNotes: resolvedBase.userNotes,
    basePostNotes: resolvedBase.postMeetingNotes,
  };
}

export function updateDraftEntry(
  meetingId: string,
  loaded: MeetingDetail | null,
  next: MeetingEditDraftInput,
  base?: NotesBaseSnapshot,
): void {
  const resolvedBase = pickDraftBase(meetingId, loaded, base);
  const draft = computeMeetingDraft(meetingId, loaded, next, resolvedBase);
  if (draft) {
    meetingEditDrafts.set(meetingId, draft);
    return;
  }
  meetingEditDrafts.delete(meetingId);
}

function didNotesDiverge(draftVal: string, baseVal: string, serverVal: string): boolean {
  return serverVal !== baseVal && serverVal !== draftVal;
}

export function hasNotesDraftConflict(
  meetingId: string,
  loaded: MeetingDetail | null,
  userNotesDraft: string,
  postNotesDraft: string,
  base?: NotesBaseSnapshot,
): boolean {
  if (!loaded || loaded.id !== meetingId) return false;
  const baseSnap = pickDraftBase(meetingId, loaded, base);
  const serverSnap = loadedNotesBase(loaded, meetingId);
  return (
    didNotesDiverge(userNotesDraft, baseSnap.userNotes, serverSnap.userNotes) ||
    didNotesDiverge(postNotesDraft, baseSnap.postMeetingNotes, serverSnap.postMeetingNotes)
  );
}

export function rebaseNotesDraftOnLatest(
  meetingId: string,
  loaded: MeetingDetail,
  next: MeetingEditDraftInput,
  base?: NotesBaseSnapshot,
): { userNotesDraft: string; postNotesDraft: string } {
  const prevBase = pickDraftBase(meetingId, null, base);
  const serverSnap = loadedNotesBase(loaded, meetingId);
  const mergedUser = mergeNoteField(serverSnap.userNotes, next.userNotesDraft, prevBase.userNotes);
  const mergedPost = mergeNoteField(serverSnap.postMeetingNotes, next.postNotesDraft, prevBase.postMeetingNotes);
  activeNotesBases.set(meetingId, serverSnap);
  updateDraftEntryForRebase(meetingId, loaded, { ...next, userNotesDraft: mergedUser, postNotesDraft: mergedPost }, serverSnap);
  return { userNotesDraft: mergedUser, postNotesDraft: mergedPost };
}

function updateDraftEntryForRebase(
  meetingId: string,
  loaded: MeetingDetail,
  next: MeetingEditDraftInput,
  updatedBase: NotesBaseSnapshot,
): void {
  const draft = computeMeetingDraft(meetingId, loaded, next, updatedBase);
  if (draft) {
    meetingEditDrafts.set(meetingId, draft);
    return;
  }
  meetingEditDrafts.delete(meetingId);
}

export function clearSavedDraftRevision(
  meetingId: string,
  kind: "notes" | "title",
  rev: number,
): void {
  const cur = meetingEditDrafts.get(meetingId);
  if (kind === "notes") {
    if (cur && cur.notesRev !== rev) return;
    activeNotesBases.delete(meetingId);
    if (!cur) return;
    if (!cur.editingTitle) {
      meetingEditDrafts.delete(meetingId);
      return;
    }
    meetingEditDrafts.set(meetingId, { ...cur, editingNotes: false, userNotesDraft: "", postNotesDraft: "" });
    return;
  }
  if (!cur || cur.titleRev !== rev) return;
  if (!cur.editingNotes) {
    meetingEditDrafts.delete(meetingId);
    return;
  }
  meetingEditDrafts.set(meetingId, { ...cur, editingTitle: false, titleDraft: "" });
}

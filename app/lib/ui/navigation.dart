import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The places the content area can be showing.
///
/// Only [library] and the playlists themselves are *places* as far as the
/// sidebar is concerned; [search], [downloads] and [settings] are tools, and
/// the sidebar draws them as bare icons beside the wordmark. They stay in one
/// enum because they are still what the content area switches between, and on
/// a phone — where there is no sidebar — they are still the bottom bar.
enum AppSection {
  library('Library', Icons.library_music_outlined, Icons.library_music),
  playlists('Playlists', Icons.queue_music_outlined, Icons.queue_music),
  search('Find music', Icons.search, Icons.search),
  downloads('Downloads', Icons.download_outlined, Icons.download),
  settings('Settings', Icons.tune_outlined, Icons.tune);

  const AppSection(this.label, this.icon, this.selectedIcon);

  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

final selectedSectionProvider =
    StateProvider<AppSection>((ref) => AppSection.library);

/// The playlist filling the content area, or null for the list of them all.
///
/// A playlist used to be a pushed route, which covered the navigation and the
/// player bar with it: opening a playlist took away the transport controls for
/// the music it was about to play. It is part of the shell now, and this is
/// what the shell switches on.
final openPlaylistProvider = StateProvider<String?>((ref) => null);

void showSection(WidgetRef ref, AppSection section) =>
    ref.read(selectedSectionProvider.notifier).state = section;

/// Text handed from the library's search box to *Find music*, waiting to be
/// looked up.
///
/// Searching the library for something that is not in it is how a user
/// discovers they have not imported it yet, and a pasted link is never in it
/// by definition. Rather than leave the search box saying "no tracks" over an
/// input the user knows is correct, submitting it carries the text across.
/// Cleared by the import screen once it has picked it up, so returning to that
/// tab later does not re-run an old search.
final pendingImportQueryProvider = StateProvider<String?>((ref) => null);

/// Sends [text] to *Find music* and shows that section.
void lookUpInFindMusic(WidgetRef ref, String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return;
  ref.read(pendingImportQueryProvider.notifier).state = trimmed;
  showSection(ref, AppSection.search);
}

/// Which of the Downloads section's two tabs is showing.
enum DownloadsTab { queue, wrongMatches }

/// Held here rather than in the screen's own state so it can be switched from
/// outside: the library's menu offers the match check, and landing on the
/// queue after asking for it would be the wrong half of the section.
final downloadsTabProvider =
    StateProvider<DownloadsTab>((ref) => DownloadsTab.queue);

/// Opens the review list for recordings that may be the wrong song.
void showWrongMatches(WidgetRef ref) {
  ref.read(downloadsTabProvider.notifier).state = DownloadsTab.wrongMatches;
  showSection(ref, AppSection.downloads);
}

/// Shows [playlistId] in the content area, leaving the shell around it.
void openPlaylist(WidgetRef ref, String playlistId) {
  ref.read(openPlaylistProvider.notifier).state = playlistId;
  showSection(ref, AppSection.playlists);
}

/// Goes back to the list of playlists.
void closePlaylist(WidgetRef ref) =>
    ref.read(openPlaylistProvider.notifier).state = null;

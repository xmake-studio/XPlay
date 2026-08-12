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

/// Shows [playlistId] in the content area, leaving the shell around it.
void openPlaylist(WidgetRef ref, String playlistId) {
  ref.read(openPlaylistProvider.notifier).state = playlistId;
  showSection(ref, AppSection.playlists);
}

/// Goes back to the list of playlists.
void closePlaylist(WidgetRef ref) =>
    ref.read(openPlaylistProvider.notifier).state = null;

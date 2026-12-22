# 3441: artist and album names are plain text on iPhone

- In `TrackDetail`'s small layout the names were buttons calling `showAlbums` /
  `showTracks`. Those only set the large layout's column lists; the iPhone browse
  tab navigates by its own path, so a tap did nothing visible. They are now plain
  text. iPad and Mac keep their buttons.
- A tap on a name in the search and history tabs now reaches the row and plays
  the track, as a tap on the title does. On the playing tab it does nothing.
- Rejected: switching to the browse tab and pushing the artist or album. It needs
  the tab selection and the navigation path lifted into `ContentView` and passed
  down to the browse views, a much larger change than removing dead buttons.

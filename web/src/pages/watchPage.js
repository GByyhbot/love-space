import watchRoomMarkup from './watchRoomMarkup'
import watchBrowseMarkup from './watchBrowseMarkup'
import watchPluginsMarkup from './watchPluginsMarkup'
export default function watchPage(props) {
  const { state } = props.models.watchPage()

  if (state.tab === 'browse') return watchBrowseMarkup(props)
  if (state.tab === 'plugins') return watchPluginsMarkup(props)
  return watchRoomMarkup(props)
}

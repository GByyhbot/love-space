import tripOverviewPage from './tripOverviewPage'
import tripDetailPage from './tripDetailPage'
export default function tripsPage(props) {
  const { state } = props.models.tripsPage()

  return state.routeParam ? tripDetailPage(props, state.routeParam) : tripOverviewPage(props)
}

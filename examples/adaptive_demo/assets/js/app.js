import { AdaptiveLiveView } from "adaptive_live_view/priv/static/adaptive_live_view.js"
import { connectLiveView } from "./live_socket"

connectLiveView({ AdaptiveLiveView })

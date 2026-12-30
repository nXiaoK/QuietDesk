import { CommandErrors, useDesktop } from "@/lib/controller"
import { Access, Permissions, Quality } from "./HostSettings"
import { ProxySettings } from "./ProxySettings"
import { PortMappings } from "./PortMappings"
import { Diagnostics } from "./Diagnostics"
import { RouteBenchmark } from "./RouteBenchmark"
import { Assistance } from "./Assistance"
import { Account } from "./Account"
import { ScreenWall } from "./ScreenWall"
import { Files } from "./FileCenter"
import { RelayPage } from "./RelaySettings"
import { Traffic } from "./Traffic"
import { Sharing } from "./Sharing"
import { Identity } from "./Identity"
import { Settings, Updates } from "./Settings"

export function Destination() {
  const { state } = useDesktop()
  const content = state.document?.content
  if (!content) return null
  function view() {
    switch (content?.kind) {
      case "permissions": return <Permissions data={content.data} />
      case "quality": return <Quality data={content.data} />
      case "access": return <Access data={content.data} />
      case "proxy": return <ProxySettings data={content.data} />
      case "mappings": return <PortMappings data={content.data} />
      case "history": return <Diagnostics data={content.data} />
      case "benchmark": return <RouteBenchmark data={content.data} />
      case "assistance": return <Assistance data={content.data} />
      case "account": return <Account data={content.data} />
      case "wall": return <ScreenWall data={content.data} />
      case "files": return <Files data={content.data} />
      case "relay": return <RelayPage data={content.data} />
      case "lines": return <Traffic data={content.data} />
      case "sharing": return <Sharing data={content.data} />
      case "identity": return <Identity data={content.data} />
      case "settings": return <Settings data={content.data} />
      case "updates": return <Updates data={content.data} />
    }
  }
  return <CommandErrors>{view()}</CommandErrors>
}

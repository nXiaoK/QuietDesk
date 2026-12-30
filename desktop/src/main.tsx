import { createRoot } from "react-dom/client"
import { App } from "@/App"
import { desktop } from "@/lib/workspace"
import "./styles.css"

createRoot(document.getElementById("root")!).render(<App host={desktop} />)

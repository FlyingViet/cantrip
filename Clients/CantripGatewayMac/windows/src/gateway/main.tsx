import { render } from "preact";
import { bridge } from "./bridge";
import "./styles/app.css";
import "./styles/phase5.css";
import { App } from "./ui/App";

document.documentElement.classList.add(`platform-${bridge.platform}`);
render(<App />, document.getElementById("app")!);

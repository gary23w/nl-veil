# Agent Garrett for Scoop

Install the [Agent Garrett desktop app](https://github.com/gary23w/agent-garrett) on Windows with [Scoop](https://scoop.sh).

```powershell
scoop bucket add agent-garrett https://github.com/gary23w/scoop-agent-garrett
scoop install agent-garrett/agent-garrett
agent-garrett
```

Use `scoop update agent-garrett` for upgrades. Close the app first. The package keeps its data under Scoop's persist folder through reinstalls and ordinary uninstalls. Other installers, including Microsoft Store, keep their own profiles.

Hosted AI uses your [Agent Garrett account](https://agent.garrettstimpson.ca/) and requires an active plan. The local Neuron helper needs the [Visual C++ v14 runtime](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist).

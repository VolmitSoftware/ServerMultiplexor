# Multiplexor

A terminal dashboard and CLI for Minecraft servers on this and other computers
and for Pterodactyl fleets, including builds, backups, content, Velocity
networks, remote profiling, and gameplay tools.

<p>
<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="https://raw.githubusercontent.com/VolmitSoftware/docs/master/servermultiplexor-assets/dashboard.png">
  <img src="https://raw.githubusercontent.com/VolmitSoftware/docs/master/servermultiplexor-assets/dashboard.webp" alt="Dashboard with seven servers, and the readings, CPU graph, and console of the selected one">
</picture>
</p>

<table>
  <tr>
    <td width="50%"><a href="https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/00-visual-guide.md"><img src="https://raw.githubusercontent.com/VolmitSoftware/docs/master/servermultiplexor-assets/create-server.png" alt="New server menu with ten platforms and the age of each cached build"><br>New server</a></td>
    <td width="50%"><a href="https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/02-dashboard.md"><img src="https://raw.githubusercontent.com/VolmitSoftware/docs/master/servermultiplexor-assets/charts.png" alt="Charts of one server for TPS, CPU, memory, players, and network, above its console"><br>Charts</a></td>
  </tr>
  <tr>
    <td width="50%"><a href="https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/14-machines.md"><img src="https://raw.githubusercontent.com/VolmitSoftware/docs/master/servermultiplexor-assets/machines.png" alt="Server list with headings for This Mac, Desktop PC, and an offline Home server"><br>Servers on other computers</a></td>
    <td width="50%"><a href="https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/13-project-builds.md"><img src="https://raw.githubusercontent.com/VolmitSoftware/docs/master/servermultiplexor-assets/projects.png" alt="Projects tab during a build, with running targets at the top and the targets of Iris expanded in the list"><br>Project builds</a></td>
  </tr>
</table>

All documentation is maintained in the [Volmit docs](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor.md).

- [Visual guide](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/00-visual-guide.md)
- [Installation and updates](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/01-installation-and-updates.md)
- [Dashboard and wizard](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/02-dashboard.md)
- [Local servers](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/03-local-servers.md)
- [Builds and content](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/04-builds-and-content.md)
- [Remote servers](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/05-remote-servers.md)
- [Remote profiling setup](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/06-remote-profiling.md)
- [Gameplay checks](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/07-gameplay-checks.md)
- [Swarms and sessions](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/08-swarms-and-sessions.md)
- [Proxy networks](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/09-proxy-networks.md)
- [Workspace and source builds](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/10-workspace-and-source.md)
- [Scenario suites](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/11-scenario-suites.md)
- [Session observer](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/12-session-observer.md)
- [Machines](https://github.com/VolmitSoftware/docs/blob/master/servermultiplexor/14-machines.md)

For gameplay with a release executable, extract the matching `multiplexor-v<version>-gameplay.tar.gz` in the Multiplexor workspace and run `multiplexor gameplay setup` with Node.js 22 or newer. Source checkouts initialize the pinned gameplay submodules during setup. Setup downloads the official 26.4 client to generate viewer textures and block models. To use a local copy, set `PRISMARINE_VIEWER_CLIENT_JAR` to the path of the 26.4 client jar before setup. The installer checks its SHA-1. Run `multiplexor gameplay doctor --version 26.4.1` to verify the installed protocol stack and viewer assets. The running viewer serves its rendering coverage report at `/textures/26.4/coverage.json`, listing special block and entity renderers, rendered effects, dynamic item models and any remaining visible geometry gaps.

Mineflayer setup applies version-checked inventory fixes after dependency installation. Server cursor updates keep the open menu and player inventory in sync; closing a container retains its current cursor and item component changes. Smithing uses the template slot on protocols that support it. Clicking an empty crafting result sends the click without waiting for an unchanged result slot; populated results still wait for the server update.

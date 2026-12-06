using System.Collections.Concurrent;

namespace Osmium.Core.Network;

// Headless Aux-Only utility sessions (file transfer + TCP/UDP port forwarding)
// kept isolated from the single remote-desktop video slot (HasActiveHostPipeline).
//
// [Controller] --(requestedProfile.auxOnly + hdr.reserved=0x0001)--> [P2PCoordinator.UtilitySessions]
//                                                                       ├── max 4 concurrent sessions
//                                                                       ├── AuxTransferChannel (0x40, KCP)
//                                                                       │     ├── FileWorkspace v2
//                                                                       │     └── PortMappingHost (TCP+UDP ctrl)
//                                                                       └── UdpTunnel (0x53, NO KCP)
public sealed partial class P2PCoordinator
{
    public const int MaxConcurrentUtilitySessions = 4;

    private readonly ConcurrentDictionary<string, IDisposable> _utilitySessions = new(StringComparer.OrdinalIgnoreCase);

    public int ActiveUtilitySessionCount => _utilitySessions.Count;

    public bool HasActiveUtilitySessions => !_utilitySessions.IsEmpty;

    public event Action? UtilitySessionsChanged;

    public void DisconnectAllUtilitySessions(bool notifyPeers = true)
    {
        var keys = _utilitySessions.Keys.ToList();
        foreach (string key in keys)
        {
            if (_utilitySessions.TryRemove(key, out var session))
            {
                try
                {
                    session.Dispose();
                }
                catch
                {
                }
            }
        }

        if (keys.Count > 0)
        {
            UtilitySessionsChanged?.Invoke();
        }
    }
}

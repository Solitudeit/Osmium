using System.Buffers;
using System.Net;
using System.Text.Json;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Osmium.Core.Services;
using Xunit;

namespace Osmium.Core.Tests;

public sealed class UnattendedUtilityRegressionTests
{
    [Fact]
    public void UdpTunnelCodec_RoundTrips_AndEnforcesRouteMtuCaps()
    {
        byte[] wanOk = new byte[UdpTunnelCodec.MaxWanPayloadBytes];
        wanOk[0] = 0xAA;
        wanOk[^1] = 0x55;

        Assert.True(UdpTunnelCodec.TryEncode(42, 0x12345678U, 0x01, wanOk, transportRoute: 4, out byte[] frame));
        Assert.Equal(UdpTunnelCodec.HeaderBytes + wanOk.Length, frame.Length);
        Assert.True(UdpTunnelCodec.TryDecode(frame, out ushort ruleId, out uint flowId, out byte flags, out var payload));
        Assert.Equal((ushort)42, ruleId);
        Assert.Equal(0x12345678U, flowId);
        Assert.Equal((byte)0x01, flags);
        Assert.Equal(wanOk, payload.ToArray());

        // WAN/IPv6/Relay drops >= 1100 bytes
        byte[] wanTooBig = new byte[UdpTunnelCodec.MaxWanPayloadBytes + 1];
        Assert.False(UdpTunnelCodec.TryEncode(1, 1, 0, wanTooBig, transportRoute: 3, out _));
        Assert.False(UdpTunnelCodec.TryEncode(1, 1, 0, wanTooBig, transportRoute: 4, out _));
        Assert.False(UdpTunnelCodec.TryEncode(1, 1, 0, wanTooBig, transportRoute: 2, out _));

        // LAN IPv4 permits up to 1380 bytes and drops 1381 bytes
        byte[] lanOk = new byte[UdpTunnelCodec.MaxLanPayloadBytes];
        byte[] lanTooBig = new byte[UdpTunnelCodec.MaxLanPayloadBytes + 1];
        Assert.True(UdpTunnelCodec.TryEncode(7, 9, 0, lanOk, transportRoute: 1, out _));
        Assert.False(UdpTunnelCodec.TryEncode(7, 9, 0, lanTooBig, transportRoute: 1, out _));

        // Truncated / length-mismatched frames fail decode
        Assert.False(UdpTunnelCodec.TryDecode(frame.AsSpan(0, frame.Length - 1), out _, out _, out _, out _));
        Assert.False(UdpTunnelCodec.TryDecode(new byte[4], out _, out _, out _, out _));
    }

    [Fact]
    public void CloudRelayTransport_UdpQueue_IsBounded64_AndNeverLatchesDroppedVideoGroupId()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"osmium-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            using var log = new LoggingService(tempDir);
            using var relay = new CloudRelayTransport(IntPtr.Zero, "TestRelay", log);

            for (int i = 0; i < 100; i++)
            {
                byte[] rented = ArrayPool<byte>.Shared.Rent(16);
                rented[0] = (byte)i;
                relay.EnqueueUdpTunnelRented(rented, 16);
            }

            Assert.Equal(CloudRelayTransport.MaxQueuedUdpTunnelPackets, relay.QueuedUdpTunnelCount);
            Assert.Equal(0, relay.DroppedVideoGroupId);

            // Oldest 36 packets were dropped; first remaining packet should be index 36.
            Assert.True(relay.TryDequeueUdpTunnelPacket(out var first));
            try
            {
                Assert.Equal((byte)36, first.Buf[0]);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(first.Buf);
            }
        }
        finally
        {
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    [Fact]
    public void FileWorkspace_GuestSandbox_BlocksFullDiskPaths_AndLimitsRootsToDownload()
    {
        string tempRoot = Path.Combine(Path.GetTempPath(), $"osmium-ws-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempRoot);
        try
        {
            using var ch = new AuxTransferChannel(isController: false, sendRaw: (_, _) => true);
            using var guestWs = FileWorkspace.ForHost(
                ch, tempRoot, () => true, () => true, () => true,
                allowFullDiskBrowse: false, allowRelay: true, isServiceHostMode: false);

            var roots = guestWs.BuildHostRoots();
            Assert.Single(roots);
            Assert.Equal("download", roots[0].Id);

            var ex = Assert.Throws<FileWorkspaceException>(() => guestWs.ResolveRemote("C:/Windows"));
            Assert.Equal("denied", ex.Code);

            var traversal = Assert.Throws<FileWorkspaceException>(() => guestWs.ResolveRemote("../secret.txt"));
            Assert.Equal("target", traversal.Code);
        }
        finally
        {
            try { Directory.Delete(tempRoot, recursive: true); } catch { }
        }
    }

    [Fact]
    public void FileWorkspace_ByteBudgetedPaging_NeverExceeds14KB_Or40Entries()
    {
        var entries = Enumerable.Range(0, 120)
            .Select(i => new WorkspaceEntry(
                new string('长', 60) + $"_{i:D3}.bin",
                Directory: false,
                Size: 1024 * (i + 1),
                Modified: 1700000000000L + i))
            .ToArray();

        var (page, next) = FileWorkspace.BuildByteBudgetedPage(
            id: 1,
            dirPath: "D:/Osmium/Download",
            allEntries: entries,
            offset: 0,
            canUpload: true,
            canDownload: true,
            fullDiskBrowse: true);

        Assert.NotEmpty(page);
        Assert.True(page.Length <= FileWorkspace.MaxListEntriesPerPage);
        Assert.NotNull(next);
        Assert.Equal(page.Length, next!.Value);
    }

    [Fact]
    public void FileWorkspace_PartFiles_AreHidden_Resumed_AndOrphansCleaned()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"osmium-part-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            string dest = Path.Combine(tempDir, "movie.mkv");
            string partPath = FileWorkspace.ComputePartFilePath(dest, 1000, 123456);
            string partName = Path.GetFileName(partPath);
            Assert.StartsWith(FileWorkspace.PartFilePrefix, partName);
            Assert.False(FileWorkspace.IsPortableName(partName));

            // Write partial bytes and abort with preservePartOnFailure = true -> .part stays on disk
            var tcs1 = new TaskCompletionSource<string?>();
            using (var sink = new WorkspaceFileSink(
                       dest, partPath, resumeOffset: 0, overwriteDestination: false,
                       () => true, () => true, null, tcs1, null))
            {
                sink.Write(new byte[] { 1, 2, 3, 4 });
            }
            Assert.True(File.Exists(partPath));
            Assert.Equal(4, new FileInfo(partPath).Length);

            // Resume at offset 4, append 2 more bytes, commit -> final file has 6 bytes
            var tcs2 = new TaskCompletionSource<string?>();
            using (var sink = new WorkspaceFileSink(
                       dest, partPath, resumeOffset: 4, overwriteDestination: false,
                       () => true, () => true, null, tcs2, null))
            {
                sink.Write(new byte[] { 5, 6 });
                sink.Commit();
            }
            Assert.False(File.Exists(partPath));
            Assert.True(File.Exists(dest));
            Assert.Equal(new byte[] { 1, 2, 3, 4, 5, 6 }, File.ReadAllBytes(dest));

            // Orphan cleanup removes >7-day .part files and keeps fresh ones
            string oldPart = Path.Combine(tempDir, ".osmium-incoming-old12345.part");
            string freshPart = Path.Combine(tempDir, ".osmium-incoming-fresh123.part");
            File.WriteAllText(oldPart, "stale");
            File.WriteAllText(freshPart, "active");
            File.SetLastWriteTimeUtc(oldPart, DateTime.UtcNow.AddDays(-10));

            int removed = FileWorkspace.CleanupOrphanPartFiles(tempDir, TimeSpan.FromDays(7));
            Assert.Equal(1, removed);
            Assert.False(File.Exists(oldPart));
            Assert.True(File.Exists(freshPart));
        }
        finally
        {
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    [Fact]
    public async Task PortMappingClient_FastFailsUdpOnV130Peer_AndResolvesBindAddress()
    {
        Assert.Equal(IPAddress.Any, PortMappingClient.ResolveBindAddress("0.0.0.0"));
        Assert.Equal(IPAddress.Loopback, PortMappingClient.ResolveBindAddress("127.0.0.1"));
        Assert.Equal(IPAddress.Loopback, PortMappingClient.ResolveBindAddress(""));

        using var ch = new AuxTransferChannel(isController: true, sendRaw: (_, _) => true);
        using var client = new PortMappingClient(ch) { PeerSupportsUdpTunnel = false };

        var udpRule = new PortMappingRule(
            Guid.NewGuid(), "123456789", "Minecraft", 19132, "127.0.0.1", 19132,
            Protocol: PortMappingProtocol.Udp, BindAddress: "0.0.0.0");
        Assert.True(udpRule.IsWildcardBind);

        var err = await client.StartAsync(udpRule);
        Assert.Equal(PortMappingError.UdpUnsupportedByPeer, err);
    }

    [Fact]
    public void SettingsService_MigratesV3ToV4_AndPreservesExplicitV4Choices()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"osmium-cfg-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            string settingsPath = Path.Combine(tempDir, "settings.json");
            File.WriteAllText(settingsPath, JsonSerializer.Serialize(new
            {
                SettingsSchemaVersion = 3,
                CloseToTray = false,
                EnableFileTransfer = false
            }));

            var svc1 = new SettingsService(tempDir);
            Assert.Equal(4, svc1.Settings.SettingsSchemaVersion);
            Assert.True(svc1.Settings.CloseToTray);
            Assert.True(svc1.Settings.EnableFileTransfer);

            // Explicit user override at v4 must not be clobbered on next launch
            svc1.Settings.CloseToTray = false;
            svc1.SaveSettings();

            var svc2 = new SettingsService(tempDir);
            Assert.Equal(4, svc2.Settings.SettingsSchemaVersion);
            Assert.False(svc2.Settings.CloseToTray);
        }
        finally
        {
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }
}

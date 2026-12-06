using Osmium.Core.Network;

namespace Osmium.App.Services;

internal static class PortMappingMessages
{
    internal static string GetError(PortMappingError error) => error switch
    {
        PortMappingError.None => string.Empty,
        PortMappingError.InvalidAddress => LocalizationService.GetString("PortMapping_ErrorInvalidAddress"),
        PortMappingError.SessionEnded => LocalizationService.GetString("PortMapping_ErrorSessionEnded"),
        PortMappingError.RuleInUse => LocalizationService.GetString("PortMapping_ErrorRuleInUse"),
        PortMappingError.ShellUnavailable => LocalizationService.GetString("PortMapping_ErrorShellUnavailable"),
        PortMappingError.MappingUnavailable => LocalizationService.GetString("PortMapping_ErrorMappingUnavailable"),
        PortMappingError.ShellDenied => LocalizationService.GetString("PortMapping_ErrorShellDenied"),
        PortMappingError.ShellBusy => LocalizationService.GetString("PortMapping_ErrorShellBusy"),
        PortMappingError.MappingDenied => LocalizationService.GetString("PortMapping_ErrorMappingDenied"),
        PortMappingError.MappingBusy => LocalizationService.GetString("PortMapping_ErrorMappingBusy"),
        PortMappingError.MappingClosed => LocalizationService.GetString("PortMapping_ErrorMappingClosed"),
        PortMappingError.LocalPortInUse => LocalizationService.GetString("PortMapping_ErrorLocalPortInUse"),
        PortMappingError.LocalListenFailed => LocalizationService.GetString("PortMapping_ErrorLocalListenFailed"),
        PortMappingError.ApprovalTimeout => LocalizationService.GetString("PortMapping_ErrorApprovalTimeout"),
        PortMappingError.UdpUnsupportedByPeer => LocalizationService.GetString("PortMapping_ErrorUdpUnsupported"),
        _ => LocalizationService.GetString("PortMapping_ErrorMappingUnavailable")
    };
}

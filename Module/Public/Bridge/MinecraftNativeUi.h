// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <cstdint>
#include <memory>
#include <string>

namespace Kyber
{
struct MinecraftNativeUiState
{
    uintptr_t settings = 0;
    bool drawEnabled = true;
};

struct MinecraftNativeUiGate
{
    bool sceneActive = false;
    bool foreground = false;
    bool freshAcknowledgement = false;
    bool menuOpen = false;
};

struct MinecraftNativeUiStatus
{
    bool interfaceVerified = false;
    bool suppressionApplied = false;
    bool restorePending = false;
    uint64_t updates = 0;
    uint64_t abandonedSettings = 0;
    uint64_t externalChanges = 0;
    std::string reason = "waiting_for_fresh_minecraft_ack";
};

class MinecraftNativeUiBackend
{
public:
    virtual ~MinecraftNativeUiBackend() = default;
    virtual bool Verify(std::string& reason) = 0;
    virtual bool ReadCurrent(MinecraftNativeUiState& state) = 0;
    // Resolves the current singleton again and changes only the expected value.
    virtual bool Write(uintptr_t settings, bool expected, bool next) = 0;
};

std::unique_ptr<MinecraftNativeUiBackend> CreateMinecraftNativeUiBackend();

// Owns only a DrawEnable transition made by this adapter. A value changed by
// another owner is preserved, and an old settings pointer is never reused.
class MinecraftNativeUiAdapter
{
public:
    explicit MinecraftNativeUiAdapter(MinecraftNativeUiBackend& backend)
        : m_backend(backend)
    {}

    void Release()
    {
        Update({});
    }

    void Update(const MinecraftNativeUiGate& gate)
    {
        m_status.suppressionApplied = false;
        std::string failure;
        m_status.interfaceVerified = m_backend.Verify(failure);
        if (!m_status.interfaceVerified)
        {
            m_status.reason = failure.empty() ? "native_ui_interface_unverified" : failure;
            PublishOwnership();
            return;
        }

        MinecraftNativeUiState current;
        if (!m_backend.ReadCurrent(current) || current.settings == 0)
        {
            m_status.reason = "current_ui_settings_unavailable";
            PublishOwnership();
            return;
        }

        if (m_settings != 0 && m_settings != current.settings)
        {
            ForgetSettings();
        }

        const bool eligible = gate.sceneActive && gate.foreground && gate.freshAcknowledgement && !gate.menuOpen;
        if (!eligible)
        {
            Restore(current);
            PublishOwnership();
            return;
        }

        if (m_fault)
        {
            m_status.reason = "native_ui_adapter_disarmed_after_external_change";
            PublishOwnership();
            return;
        }

        if (!m_armed)
        {
            m_settings = current.settings;
            m_baseline = current.drawEnabled;
            m_armed = true;
            if (m_baseline)
            {
                // Record prospective ownership before the write so a partial
                // operation remains visible as pending restoration.
                m_owned = true;
                if (!m_backend.Write(m_settings, true, false))
                {
                    m_fault = true;
                    m_status.reason = "native_ui_suppression_write_or_readback_failed";
                    PublishOwnership();
                    return;
                }
                MinecraftNativeUiState after;
                if (!m_backend.ReadCurrent(after) || after.settings != m_settings || after.drawEnabled)
                {
                    m_fault = true;
                    m_status.reason = "native_ui_suppression_readback_changed";
                    PublishOwnership();
                    return;
                }
            }
        }
        else if (current.settings != m_settings || current.drawEnabled != (m_owned ? false : m_baseline))
        {
            // Any unowned transition during our lease may be an external
            // settings change. Do not fight it or later restore over it.
            ++m_status.externalChanges;
            m_owned = false;
            m_armed = false;
            m_fault = true;
            m_settings = 0;
            m_status.reason = "native_ui_external_change_preserved";
            PublishOwnership();
            return;
        }

        m_status.suppressionApplied = m_owned || !m_baseline;
        ++m_status.updates;
        m_status.reason = m_status.suppressionApplied ? "native_ui_suppressed" : "native_ui_already_disabled";
        PublishOwnership();
    }

    const MinecraftNativeUiStatus& Status() const
    {
        return m_status;
    }

private:
    void Restore(const MinecraftNativeUiState& current)
    {
        if (!m_armed)
        {
            // Releasing the lease rearms a later explicit F4 session.
            m_fault = false;
            m_settings = 0;
            m_status.reason = "waiting_for_fresh_minecraft_ack";
            return;
        }
        if (current.settings != m_settings)
        {
            ForgetSettings();
            m_status.reason = "native_ui_settings_replaced_restore_abandoned";
            return;
        }
        if (m_owned)
        {
            if (!current.drawEnabled)
            {
                if (!m_backend.Write(m_settings, false, m_baseline))
                {
                    m_status.reason = "native_ui_restore_write_or_readback_failed";
                    PublishOwnership();
                    return;
                }
                MinecraftNativeUiState after;
                if (!m_backend.ReadCurrent(after) || after.settings != m_settings || after.drawEnabled != m_baseline)
                {
                    m_status.reason = "native_ui_restore_readback_changed";
                    PublishOwnership();
                    return;
                }
            }
            else
            {
                // Someone else already changed the value back. Preserve it.
                ++m_status.externalChanges;
            }
        }
        else if (current.drawEnabled != m_baseline)
        {
            // A setting that began disabled changed independently; it was
            // never ours to write or restore.
            ++m_status.externalChanges;
        }
        m_owned = false;
        m_armed = false;
        m_settings = 0;
        m_fault = false;
        m_status.reason = "native_ui_restored";
    }

    void ForgetSettings()
    {
        if (m_owned)
            ++m_status.abandonedSettings;
        m_settings = 0;
        m_owned = false;
        m_armed = false;
        m_fault = false;
        PublishOwnership();
    }

    void PublishOwnership()
    {
        m_status.restorePending = m_owned;
    }

    MinecraftNativeUiBackend& m_backend;
    uintptr_t m_settings = 0;
    bool m_baseline = true;
    bool m_owned = false;
    bool m_armed = false;
    bool m_fault = false;
    MinecraftNativeUiStatus m_status;
};
} // namespace Kyber

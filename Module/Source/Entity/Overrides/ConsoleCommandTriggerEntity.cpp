// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <Entity/Overrides/ConsoleCommandTriggerEntity.h>

#include <Entity/KyberSettings.h>
#include <Core/Program.h>

namespace Kyber
{
static void** g_realmContext = (void**) 0x143FBA4B8;
TL_DECLARE_FUNC(0x1471A19F0, void*, RealmContext_setCurrentContext, void* context);

KB_IMPLEMENT_ENTITY_OVERRIDE(ConsoleCommandTriggerEntity, ConsoleCommandTriggerEntityData);

ConsoleCommandTriggerEntity::ConsoleCommandTriggerEntity(EntityManager* entityManager, NativeEntity* entity, ConsoleCommandTriggerEntityData* data)
    : KyberEntity(entity, data)
    , m_commandCount(0)
{
    auto delegate = fastdelegate::MakeDelegate(this, &ConsoleCommandTriggerEntity::Execute);

    if (!data->CommandName || !*data->CommandName) return;
    m_name = data->CommandName;

    // We override it in Console.cpp
    if (_stricmp(data->CommandName, "restart") == 0)
    {
        return;
    }
    
    ConsoleRegistry_registerInstanceMethod(delegate, m_name.c_str(), "Kyber");

    SetWantUpdates(true);
}

ConsoleCommandTriggerEntity::~ConsoleCommandTriggerEntity()
{
    if (g_program->m_console && !m_name.empty())
        g_program->m_console->UnregisterCommand(m_name.c_str(), "Kyber", fastdelegate::MakeDelegate(this, &ConsoleCommandTriggerEntity::Execute));
}

void ConsoleCommandTriggerEntity::Execute(ConsoleContext& cc)
{
    m_commandCount.store(1);
}

void ConsoleCommandTriggerEntity::Update(const UpdateParameters& params)
{
    if (!m_commandCount.exchange(0))
    {
        return;
    }

    void* prev = RealmContext_setCurrentContext(g_realmContext[m_nativeEntity->GetRealm()]);
    KYBER_LOG(Info, "[Room] Trigger " << m_name);
    FireEvent("OnCommand");
    RealmContext_setCurrentContext(prev);
}
} // namespace Kyber

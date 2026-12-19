"""连接维护批次中的描述、画像接口与交互快照。"""

from src.agent.memory.contracts import MemoryAccess, ProfileHistory, ProfileProposal, UserProfileSnapshot
from src.utils.owned_operation import complete_owned


async def propose_profile(memory, invocation, current_description: str, history: ProfileHistory) -> str | None:
    user_id = invocation.require_user_id()
    access = MemoryAccess(invocation.character_id, user_id)
    proposal = await memory.propose_user_profile(
        access, history, UserProfileSnapshot(user_id, current_description), call=invocation.model_call
    )
    if proposal is None:
        return None
    if proposal.user_id != user_id:
        raise PermissionError("画像提案所属用户与交互不一致")
    return proposal.description


async def apply_frozen_profile(memory, invocation, user_context, description: str | None) -> bool:
    if description is None:
        return False
    user_id = invocation.require_user_id()
    access = MemoryAccess(invocation.character_id, user_id)

    async def commit_and_refresh() -> bool:
        result = await memory.commit_user_profile(access, ProfileProposal(user_id, description))
        await user_context.refresh_profile(result.profile)
        return result.status == "updated"

    return await complete_owned(commit_and_refresh())

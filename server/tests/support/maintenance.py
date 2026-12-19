"""维护算法测试装配与独立画像正本替身。"""

from src.agent.memory.contracts import ProfileCommitResult, ProfileProposal, UserProfileSnapshot
from src.agent.skills.cognitive_maintenance import CognitiveMaintenanceSkill


class ProfileMemory:
    def __init__(self, *, description="旧画像", proposal="新画像", failures=0):
        self.description = description
        self.proposal = proposal
        self.failures = failures
        self.profile_inputs = []
        self.commits = []

    async def propose_user_profile(self, access, history, current_profile, *, call):
        self.profile_inputs.append(history)
        return ProfileProposal(access.user_id, self.proposal) if self.proposal is not None else None

    async def commit_user_profile(self, access, proposal):
        self.commits.append(proposal)
        if self.failures:
            self.failures -= 1
            raise RuntimeError("profile commit unavailable")
        status = "unchanged" if self.description == proposal.description else "updated"
        self.description = proposal.description
        return ProfileCommitResult(status, UserProfileSnapshot(access.user_id, self.description))


def make_maintenance(*, memory, compaction, call_maintenance=None):
    skill = CognitiveMaintenanceSkill({}, llm_service=None, memory=memory)
    skill._compaction = compaction
    if call_maintenance is not None:
        skill._call_maintenance = call_maintenance
    return skill

#include "lifecycle_policy.hpp"
#include <gtest/gtest.h>

namespace {
using agentluo::detail::LifecyclePolicy;
using agentluo::detail::LifecycleState;

TEST(LifecyclePolicy, PreparationCanRetireWithoutCallingModuleHooks) {
    LifecyclePolicy policy;
    EXPECT_FALSE(policy.needs_stop());
    EXPECT_FALSE(policy.needs_shutdown());
    EXPECT_FALSE(policy.advance(LifecycleState::Started));
    EXPECT_EQ(policy.state(), LifecycleState::Prepared);
    EXPECT_TRUE(policy.advance(LifecycleState::Retired));
    EXPECT_FALSE(policy.advance(LifecycleState::Initializing));
    EXPECT_FALSE(policy.advance(LifecycleState::Retired));
}

TEST(LifecyclePolicy, FailedInitStillRequiresShutdownButNeverStop) {
    LifecyclePolicy policy;
    ASSERT_TRUE(policy.advance(LifecycleState::Initializing));
    EXPECT_FALSE(policy.needs_stop());
    EXPECT_TRUE(policy.needs_shutdown());
    EXPECT_FALSE(policy.advance(LifecycleState::Retired));
    EXPECT_FALSE(policy.advance(LifecycleState::Stopping));
    ASSERT_TRUE(policy.advance(LifecycleState::ShuttingDown));
    ASSERT_TRUE(policy.advance(LifecycleState::Shutdown));
    EXPECT_FALSE(policy.needs_shutdown());
    EXPECT_TRUE(policy.advance(LifecycleState::Retired));
}

TEST(LifecyclePolicy, FailedAndSuccessfulStartHaveTheSameCleanupObligations) {
    for (const bool start_succeeded : {false, true}) {
        LifecyclePolicy policy;
        ASSERT_TRUE(policy.advance(LifecycleState::Initializing));
        ASSERT_TRUE(policy.advance(LifecycleState::Initialized));
        EXPECT_TRUE(policy.needs_shutdown());
        ASSERT_TRUE(policy.advance(LifecycleState::Starting));
        if (start_succeeded)
            ASSERT_TRUE(policy.advance(LifecycleState::Started));
        EXPECT_TRUE(policy.needs_stop());
        EXPECT_TRUE(policy.needs_shutdown());
        EXPECT_FALSE(policy.advance(LifecycleState::ShuttingDown));
        ASSERT_TRUE(policy.advance(LifecycleState::Stopping));
        ASSERT_TRUE(policy.advance(LifecycleState::Stopped));
        EXPECT_FALSE(policy.needs_stop());
        EXPECT_TRUE(policy.needs_shutdown());
        EXPECT_FALSE(policy.advance(LifecycleState::Starting));
        ASSERT_TRUE(policy.advance(LifecycleState::ShuttingDown));
        ASSERT_TRUE(policy.advance(LifecycleState::Shutdown));
        EXPECT_TRUE(policy.advance(LifecycleState::Retired));
    }
}

TEST(LifecyclePolicy, RejectionPrecedenceProtectsOwnerStateBeforeCallbackChecks) {
    using agentluo::ModuleError;
    EXPECT_EQ(LifecyclePolicy::mutation_rejection(false, true, true), ModuleError::WrongThread);
    EXPECT_EQ(LifecyclePolicy::mutation_rejection(true, true, true), ModuleError::ReentrantMutation);
    EXPECT_EQ(LifecyclePolicy::mutation_rejection(true, false, true), ModuleError::EventCallbackMutation);
    EXPECT_EQ(LifecyclePolicy::mutation_rejection(true, false, false), ModuleError::None);
}
}

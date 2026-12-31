package workflowpolicy_test

import (
	"testing"

	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"
)

const pinnedSmokeAgentRef = "7ec83206b11430b8b859fee11cf33fe375f253a3"

func TestPolicy_NezhaLeanSmokeWorkflow(t *testing.T) {
	// Given
	data := readNezhaQualityWorkflow(t)
	var workflow qualityWorkflow
	require.NoError(t, yaml.Unmarshal(data, &workflow))

	// When
	smokeJob, exists := workflow.Jobs["lean-e2e-smoke"]

	// Then
	require.True(t, exists)
	_, retiredStressExists := workflow.Jobs["agentcompat-stress"]
	require.False(t, retiredStressExists, "upstream agent stress job must stay removed")
	require.Equal(t, "Lean cross-repo E2E smoke", smokeJob.Name)
	require.Equal(t, "ubuntu-24.04", smokeJob.RunsOn)
	require.Equal(t, 15, smokeJob.TimeoutMinutes)
	require.Len(t, smokeJob.Steps, 4)

	panelCheckout := smokeJob.Steps[0]
	require.Equal(t, "actions/checkout@v7.0.1", panelCheckout.Uses)
	require.Empty(t, panelCheckout.With.Repository)
	require.Empty(t, panelCheckout.With.Ref)
	require.Equal(t, "panel", panelCheckout.With.Path)
	require.NotNil(t, panelCheckout.With.PersistCredentials)
	require.False(t, *panelCheckout.With.PersistCredentials)

	agentCheckout := smokeJob.Steps[1]
	require.Equal(t, "actions/checkout@v7.0.1", agentCheckout.Uses)
	require.Equal(t, "Activity163/PeiQi-NeZha-Agent", agentCheckout.With.Repository)
	require.Equal(t, pinnedSmokeAgentRef, agentCheckout.With.Ref)
	require.Equal(t, "agent", agentCheckout.With.Path)
	require.NotNil(t, agentCheckout.With.PersistCredentials)
	require.False(t, *agentCheckout.With.PersistCredentials)

	setupGo := smokeJob.Steps[2]
	require.Equal(t, "actions/setup-go@v7", setupGo.Uses)
	require.Equal(t, "^1.26.6", setupGo.With.GoVersion)
	require.NotNil(t, setupGo.With.Cache)
	require.False(t, *setupGo.With.Cache)

	runStep := smokeJob.stepNamed(t, "Run lean cross-repo smoke")
	require.Equal(t, "${{ github.workspace }}/panel", runStep.Env.NezhaPanelDir)
	require.Equal(t, "${{ github.workspace }}/agent", runStep.Env.NezhaAgentDir)
	require.Equal(t, "bash panel/script/e2e-smoke.sh", runStep.Run)
}

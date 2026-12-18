defmodule Loom.Dream.PromptTest do
  use ExUnit.Case, async: true

  alias Loom.Dream.Prompt

  defp build(extra) do
    Prompt.build(
      Map.merge(
        %{
          memory_dir: "/tmp/mem",
          scope_name: "NGDE",
          sessions: [],
          last_run_at: nil,
          utc_offset: 480,
          others: []
        },
        extra
      )
    )
  end

  test "an earlier night's open part is shown, to ask again or take off" do
    text =
      build(%{
        leftover: %{
          "summary" => "3 项待定",
          "detail" => "1. 销毁 API\n2. 删令牌",
          "posted_at" => 1_761_789_600_000
        }
      })

    assert text =~ "Still in the user's bell from an earlier sleep of yours (2025-10-30 10:00)"
    assert text =~ "      1. 销毁 API\n      2. 删令牌"
    assert text =~ "`loom-notice withdraw sleep`"
  end

  test "nothing left over, nothing said" do
    refute build(%{}) =~ "Still in the user's bell"
    refute build(%{leftover: nil}) =~ "Still in the user's bell"
  end
end

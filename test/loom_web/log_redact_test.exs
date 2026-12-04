defmodule LoomWeb.LogRedactTest do
  use ExUnit.Case, async: true

  @secret "AWS_SECRET_ACCESS_KEY=abc123"

  test "message, draft and note text never reach the parameter log" do
    for key <- ~w(text draft note detail prompt content data bytes cmd token) do
      filtered = Phoenix.Logger.filter_values(%{key => @secret, "id" => "a_x"})
      assert filtered[key] == "[FILTERED]", "#{key} was logged"
      assert filtered["id"] == "a_x"
    end
  end

  test "nested text (a submit with files and refs) is filtered too" do
    params = %{"client_msg_id" => "c_1", "text" => @secret, "files" => [%{"path" => "/x", "text" => @secret}]}
    refute inspect(Phoenix.Logger.filter_values(params)) =~ "abc123"
  end
end

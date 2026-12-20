defmodule Loom.Agent.Shots do
  @moduledoc """
  Images a tool handed back to the model — a screenshot read with `Read`, a
  browser capture — kept so the page can show them.

  The transcript line only says `[image]`: the bytes are base64 in Claude
  Code's output and would make `events.jsonl` megabytes long. They are written
  here instead, under the session's own `shots/`, and the `tool_result` event
  names them (`images: [%{name, media_type}]`). The name is the content's hash,
  so a replayed or repeated image is one file, and a name never comes to mean a
  different picture (served with a long cache for that reason).

  Inside the session directory like `files/`: deleting the session takes them
  along.
  """

  require Logger

  alias Loom.Agent.Store

  @types %{
    "image/png" => "png",
    "image/jpeg" => "jpg",
    "image/gif" => "gif",
    "image/webp" => "webp"
  }

  @name ~r/\A[0-9a-f]{20}\.(png|jpg|gif|webp)\z/

  def dir(id), do: Path.join(Store.session_dir(id), "shots")

  @doc """
  Save every base64 image in a tool result's content blocks. Returns the ones
  written as `%{name, media_type}`; anything that is not a usable image, or a
  write that fails, is skipped (the result still shows as `[image]`).
  """
  def save_all(nil, _blocks), do: []

  def save_all(id, blocks) when is_list(blocks) do
    for block <- blocks, shot = save(id, block), shot != nil, uniq: true, do: shot
  end

  def save_all(_id, _content), do: []

  defp save(id, %{
         "type" => "image",
         "source" => %{"type" => "base64", "media_type" => type, "data" => data}
       })
       when is_map_key(@types, type) and is_binary(data) do
    with {:ok, bytes} <- Base.decode64(data, ignore: :whitespace),
         name = name(bytes, type),
         path = Path.join(dir(id), name),
         :ok <- write(path, bytes) do
      %{name: name, media_type: type}
    else
      :error ->
        nil

      {:error, reason} ->
        Logger.warning("Loom.Agent.Shots: could not save an image for #{id}: #{inspect(reason)}")
        nil
    end
  rescue
    # An id that is not a session's (a test handle, a broken meta) is not
    # worth a crash in the middle of a turn.
    ArgumentError -> nil
  end

  defp save(_id, _block), do: nil

  defp name(bytes, type) do
    hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) |> binary_part(0, 20)
    hash <> "." <> Map.fetch!(@types, type)
  end

  defp write(path, bytes) do
    if File.regular?(path) do
      :ok
    else
      with :ok <- File.mkdir_p(Path.dirname(path)) do
        tmp = path <> ".tmp"

        with :ok <- File.write(tmp, bytes), do: File.rename(tmp, path)
      end
    end
  end

  @doc "The file behind a name from an event, or `:error` for anything else."
  def path(id, name) when is_binary(name) do
    path = Path.join(dir(id), name)
    if Regex.match?(@name, name) and File.regular?(path), do: {:ok, path}, else: :error
  rescue
    ArgumentError -> :error
  end

  def path(_id, _name), do: :error
end

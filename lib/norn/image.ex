defmodule Norn.Image do
  @moduledoc "One-turn PNG or JPEG attachments. The bytes stay out of transcripts."
  def load(nil), do: {:ok, nil}

  def load(path) do
    with {:ok, %{type: :regular, size: size}} when size <= 4_194_304 <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         type when is_binary(type) <- mime(bytes) do
      {:ok, "data:image/" <> type <> ";base64," <> Base.encode64(bytes)}
    else
      _ -> {:error, :expected_png_or_jpeg_up_to_4_mib}
    end
  end

  defp mime(<<137, "PNG", 13, 10, 26, 10, _::binary>>), do: "png"
  defp mime(<<255, 216, 255, _::binary>>), do: "jpeg"
  defp mime(_), do: nil

  def split("data:" <> data) do
    [mime, bytes] = String.split(data, ";base64,", parts: 2)
    {mime, bytes}
  end
end

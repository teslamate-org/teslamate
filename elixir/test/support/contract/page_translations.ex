defmodule TeslaMate.Contract.PageTranslations do
  @moduledoc """
  What a page says in another language than English. `given` and the result are
  those of the contract `page_texts`; the cases are in a file of their own, so
  that the check of the English spelling can leave them out.
  """
  @behaviour TeslaMate.Contract

  @impl true
  defdelegate run(given), to: TeslaMate.Contract.PageTexts
end

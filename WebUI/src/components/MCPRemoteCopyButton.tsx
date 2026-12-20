import { Icons } from "./Icons";

interface CopyButtonProps {
  copied: boolean;
  label: string;
  onCopy: () => void;
}

export function MCPRemoteCopyButton({ copied, label, onCopy }: CopyButtonProps) {
  return (
    <button
      className="btn g sm mcp-copy"
      type="button"
      onClick={onCopy}
      aria-label={label}
      data-tip={copied ? "Copied" : label}
    >
      {copied ? <Icons.check /> : <Icons.copy />}
      <span>{copied ? "Copied" : "Copy"}</span>
    </button>
  );
}

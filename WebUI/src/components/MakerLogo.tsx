import { ModelMakerLogo, inferMaker, isModelMaker } from "./BrandLogos";
import "../screens/speech-models.css";

/** The maker's official logo for a model (Swift's `maker`, else inferred from its name). */
export function MakerLogo({ model, size = 18 }: { model: { id: string; displayName: string; maker?: string }; size?: number }) {
  const maker = isModelMaker(model.maker) ? model.maker : inferMaker(model.id, model.displayName);
  return <span className="mdl-logo" aria-hidden="true"><ModelMakerLogo maker={maker ?? model.displayName} size={size} /></span>;
}

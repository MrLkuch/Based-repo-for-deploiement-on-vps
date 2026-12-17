import { Router } from "express";
import { authController } from "./controllers/auth.controller";
import { bookController } from "./controllers/book.controller";
import { categoryController } from "./controllers/category.controller";
import { authenticate, requireAdmin } from "./middlewares/auth.middleware";
import {
  validateBook,
  validateBookQuery,
  validateIdParam,
  validateLogin,
  validateSignup,
} from "./middlewares/validation.middleware";

// /auth : public
export const authRouter = Router();
authRouter.post("/signup", validateSignup, authController.signup);
authRouter.post("/login", validateLogin, authController.login);
authRouter.get("/", authController.healthCheck);

// /categories : public, lecture seule (aucune route d'écriture n'existe)
export const categoryRouter = Router();
categoryRouter.get("/", categoryController.list);
categoryRouter.get("/:id", validateIdParam, categoryController.get);

// /books : lecture pour tout utilisateur connecté, écriture réservée à l'admin
export const bookRouter = Router();
bookRouter.use(authenticate);
bookRouter.get("/", validateBookQuery, bookController.list);
bookRouter.get("/:id", validateIdParam, bookController.get);
bookRouter.post("/", requireAdmin, validateBook, bookController.create);
bookRouter.put("/:id", requireAdmin, validateIdParam, validateBook, bookController.update);
bookRouter.delete("/:id", requireAdmin, validateIdParam, bookController.remove);

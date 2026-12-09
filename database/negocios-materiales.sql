alter table minery_business.products drop constraint if exists products_material_check;
alter table minery_business.products add constraint products_material_check check(material in ('Oro','Plata','Esmeralda','Otro'));
